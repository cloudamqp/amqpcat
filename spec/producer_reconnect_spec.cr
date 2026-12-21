require "./spec_helper"
require "socket"

private class MockAMQPServer
  alias Frame = AMQ::Protocol::Frame

  getter port : Int32
  getter heartbeats = [] of UInt16
  getter messages = [] of String
  getter connections = 0
  property drop_on_message : Int32? = nil
  property drop_before_ack : Bool = false
  property drop_after_setup : Bool = false
  property reject_message : String? = nil
  property failing_channel_opens = 0

  @server : TCPServer
  @active_sockets = [] of TCPSocket
  @closed = false

  def initialize
    @server = TCPServer.new("127.0.0.1", 0)
    @port = @server.local_address.port
    spawn accept_loop
  end

  def uri(query : String = "")
    query.empty? ? "amqp://127.0.0.1:#{@port}" : "amqp://127.0.0.1:#{@port}?#{query}"
  end

  def open_connections
    @active_sockets.count { |s| !s.closed? }
  end

  def drop_all_connections
    @active_sockets.each { |s| s.close rescue nil }
    @active_sockets.clear
  end

  def close
    @closed = true
    drop_all_connections
    @server.close rescue nil
  end

  private def accept_loop
    until @closed
      client = @server.accept?
      break unless client
      client.tcp_nodelay = true
      @connections += 1
      @active_sockets << client
      spawn handle_client(client)
    end
  end

  private def handle_client(io : TCPSocket)
    proto = Bytes.new(8)
    io.read_fully(proto)
    stream = AMQ::Protocol::Stream.new(io)
    io.write_bytes Frame::Connection::Start.new, IO::ByteFormat::NetworkEndian
    io.flush

    stream.next_frame { |_| } # StartOk
    io.write_bytes Frame::Connection::Tune.new(channel_max: 2048_u16, frame_max: 131_072_u32, heartbeat: 60_u16), IO::ByteFormat::NetworkEndian
    io.flush

    stream.next_frame do |f|
      if tune_ok = f.as?(Frame::Connection::TuneOk)
        @heartbeats << tune_ok.heartbeat
      end
    end

    stream.next_frame { |_| } # Connection::Open
    io.write_bytes Frame::Connection::OpenOk.new(""), IO::ByteFormat::NetworkEndian
    io.flush

    confirm_mode = false
    delivery_tag = 0_u64

    loop do
      stream.next_frame do |f|
        case f
        when Frame::Channel::Open
          if @failing_channel_opens > 0
            @failing_channel_opens -= 1
            io.write_bytes Frame::Channel::Close.new(f.channel, 504_u16, "CHANNEL_ERROR", 0_u16, 0_u16), IO::ByteFormat::NetworkEndian
            io.flush
            next
          end
          io.write_bytes Frame::Channel::OpenOk.new(f.channel), IO::ByteFormat::NetworkEndian
          io.flush
          if @drop_after_setup
            sleep 20.milliseconds # let the client finish its setup
            return
          end
        when Frame::Confirm::Select
          confirm_mode = true
          unless f.no_wait?
            io.write_bytes Frame::Confirm::SelectOk.new(f.channel), IO::ByteFormat::NetworkEndian
            io.flush
          end
        when Frame::Basic::Publish
          # header and body follow
        when Frame::Header
          # body follows
        when Frame::Body
          bytes = Bytes.new(f.body_size)
          f.body.read_fully(bytes)
          body = String.new(bytes)
          delivery_tag += 1
          if @drop_before_ack && confirm_mode
            @drop_before_ack = false
            io.close
            return
          end
          if body == @reject_message
            io.write_bytes Frame::Channel::Close.new(f.channel, 406_u16, "PRECONDITION_FAILED", 60_u16, 40_u16), IO::ByteFormat::NetworkEndian
            io.flush
            next
          end
          @messages << body
          if confirm_mode
            io.write_bytes Frame::Basic::Ack.new(f.channel, delivery_tag, false), IO::ByteFormat::NetworkEndian
            io.flush
          end
          if @drop_on_message == @messages.size
            @drop_on_message = nil
            io.close
            return
          end
        when Frame::Connection::Close
          io.write_bytes Frame::Connection::CloseOk.new, IO::ByteFormat::NetworkEndian
          io.flush
          return
        end
      end
    end
  rescue IO::Error
    # connection dropped
  ensure
    io.close rescue nil
  end
end

private class FailingIO < IO
  def read(slice : Bytes)
    raise IO::Error.new("read failed")
  end

  def write(slice : Bytes) : Nil
  end
end

private def wait_for(description, timeout = 5.seconds, &)
  deadline = Time.instant + timeout
  until yield
    fail "Timed out waiting for #{description}" if Time.instant > deadline
    sleep 5.milliseconds
  end
end

# Runs a producer in the background, yields the pipe it reads from, and then
# waits for it to finish.
private def with_producer(server, publish_confirm = false, reconnect_delay = 10.milliseconds, &)
  r, w = IO.pipe
  done = Channel(Exception?).new(1)
  spawn do
    AMQPCat.new(server.uri).produce("", "test-queue", "direct", publish_confirm,
      AMQP::Client::Properties.new, input: r, reconnect_delay: reconnect_delay)
    done.send(nil)
  rescue ex
    done.send(ex)
  end

  yield w

  w.close
  select
  when ex = done.receive
    raise ex if ex
  when timeout(5.seconds)
    fail "Timed out waiting for the producer to finish"
  end
ensure
  w.try &.close
  server.close
end

describe "AMQPCat heartbeat and producer reconnect" do
  it "uses 60s default heartbeat when not specified in URI" do
    server = MockAMQPServer.new
    begin
      cat = AMQPCat.new(server.uri)
      conn = cat.connect
      conn.close
      server.heartbeats.should eq [60_u16]
    ensure
      server.close
    end
  end

  it "preserves explicit heartbeat query parameter" do
    server = MockAMQPServer.new
    begin
      cat1 = AMQPCat.new(server.uri("heartbeat=15"))
      cat1.connect.close
      cat2 = AMQPCat.new(server.uri("heartbeat=0"))
      cat2.connect.close
      server.heartbeats.should eq [15_u16, 0_u16]
    ensure
      server.close
    end
  end

  it "reconnects producer after idle server EOF and delivers subsequent messages" do
    server = MockAMQPServer.new
    with_producer(server) do |w|
      w.puts "test1"
      w.puts "test2"
      wait_for("the first messages") { server.messages == ["test1", "test2"] }

      # Simulate unexpected server EOF while producer is idle
      server.drop_all_connections
      wait_for("a reconnect") { server.connections >= 2 }

      w.puts "test3"
    end
    server.messages.should eq ["test1", "test2", "test3"]
  end

  it "retries the current line when disconnected during publish confirm" do
    server = MockAMQPServer.new
    server.drop_before_ack = true
    with_producer(server, publish_confirm: true) do |w|
      w.puts "retry-me"
      w.puts "after-retry"
    end
    server.connections.should eq 2
    server.messages.should eq ["retry-me", "after-retry"]
  end

  it "skips a line rejected by the server and closes the old connection" do
    server = MockAMQPServer.new
    server.reject_message = "too-large"
    with_producer(server, publish_confirm: true) do |w|
      w.puts "before"
      w.puts "too-large"
      w.puts "after"
      wait_for("the remaining message") { server.messages == ["before", "after"] }
      wait_for("the old connection to close") { server.open_connections == 1 }
    end
    server.connections.should eq 2
  end

  it "closes connections where the setup failed" do
    server = MockAMQPServer.new
    server.failing_channel_opens = 3
    with_producer(server) do |w|
      w.puts "test"
      wait_for("the message") { server.messages == ["test"] }
      wait_for("failed connections to close") { server.open_connections == 1 }
    end
    server.connections.should eq 4
  end

  it "throttles reconnects when the server drops connections after setup" do
    server = MockAMQPServer.new
    server.drop_after_setup = true
    with_producer(server, reconnect_delay: 100.milliseconds) do
      wait_for("a reconnect") { server.connections >= 2 }
      sleep 300.milliseconds
      server.connections.should be <= 6
      server.drop_after_setup = false
    end
  end

  it "stops reconnecting and closes the connection when reading input fails" do
    server = MockAMQPServer.new
    begin
      cat = AMQPCat.new(server.uri)
      expect_raises(IO::Error, "read failed") do
        cat.produce("", "test-queue", "direct", false, AMQP::Client::Properties.new,
          input: FailingIO.new, reconnect_delay: 10.milliseconds)
      end
      wait_for("the connection to close") { server.open_connections == 0 }
      sleep 50.milliseconds
      server.connections.should eq 1
    ensure
      server.close
    end
  end
end
