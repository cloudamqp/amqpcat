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
          io.write_bytes Frame::Channel::OpenOk.new(f.channel), IO::ByteFormat::NetworkEndian
          io.flush
        when Frame::Confirm::Select
          confirm_mode = true
          unless f.no_wait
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
    begin
      r, w = IO.pipe
      cat = AMQPCat.new(server.uri)
      props = AMQP::Client::Properties.new

      done = Channel(Nil).new
      spawn do
        cat.produce("", "test-queue", "direct", false, props, input: r, reconnect_delay: 10.milliseconds)
        done.send(nil)
      end

      w.puts "test1"
      w.puts "test2"
      w.flush
      sleep 50.milliseconds
      server.messages.should eq ["test1", "test2"]

      # Simulate unexpected server EOF while producer is idle
      server.drop_all_connections
      sleep 80.milliseconds
      server.connections.should be >= 2

      w.puts "test3"
      w.close
      done.receive

      server.messages.should eq ["test1", "test2", "test3"]
    ensure
      server.close
    end
  end

  it "retries the current line when disconnected during publish confirm" do
    server = MockAMQPServer.new
    server.drop_before_ack = true
    begin
      r, w = IO.pipe
      cat = AMQPCat.new(server.uri)
      props = AMQP::Client::Properties.new

      done = Channel(Nil).new
      spawn do
        cat.produce("", "test-queue", "direct", true, props, input: r, reconnect_delay: 10.milliseconds)
        done.send(nil)
      end

      w.puts "retry-me"
      w.puts "after-retry"
      w.close
      done.receive

      server.connections.should be >= 2
      server.messages.should eq ["retry-me", "after-retry"]
    ensure
      server.close
    end
  end
end
