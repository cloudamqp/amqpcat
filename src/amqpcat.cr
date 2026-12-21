require "amqp-client"
require "compress/deflate"
require "compress/gzip"
require "mime"
require "./version"

class AMQPCat
  DEFAULT_HEARTBEAT = 60

  def initialize(uri)
    u = URI.parse(uri)
    p = u.query_params
    p["name"] = "AMQPCat #{VERSION}"
    p["heartbeat"] = DEFAULT_HEARTBEAT.to_s unless p.has_key?("heartbeat")
    u.query = p.to_s
    @client = AMQP::Client.new(u)
  end

  def connect
    @client.connect
  end

  def produce(exchange : String, routing_key : String, exchange_type : String, publish_confirm : Bool, props : AMQP::Client::Properties, input : IO = STDIN, reconnect_delay : Time::Span = 2.seconds)
    IO::FileDescriptor.set_blocking(input.fd, false) if input.is_a?(IO::FileDescriptor)
    mutex = Mutex.new
    session : ProducerSession? = nil
    last_attempt : Time::Instant? = nil
    stopped = false
    dropped = Channel(Bool).new(1)

    on_drop = -> do
      return if stopped
      select
      when dropped.send(true)
      else # a reconnect is already pending
      end
    end

    # Returns a usable session, reconnecting if needed. Attempts are always
    # `reconnect_delay` apart, also when the last one succeeded, so a server
    # that accepts and then drops connections isn't hammered.
    ensure_session = -> : ProducerSession? do
      mutex.synchronize do
        until stopped
          current = session
          break current if current && current.usable?
          current.try &.discard
          session = nil
          if last = last_attempt
            wait = reconnect_delay - last.elapsed
            sleep wait if wait.positive?
            break if stopped
          end
          begin
            session = connect_producer(exchange, exchange_type, on_drop)
          rescue ex
            STDERR.puts error_message(ex)
          ensure
            last_attempt = Time.instant
          end
        end
      end
    end

    # Reconnects while the main loop is waiting for input
    spawn do
      while dropped.receive?
        ensure_session.call
      end
    end

    begin
      ensure_session.call
      while line = input.gets
        while current = ensure_session.call
          break if publish_line(current, line, exchange, routing_key, publish_confirm, props)
        end
      end
    ensure
      stopped = true
      dropped.close
      mutex.synchronize { session.try &.close }
    end
  end

  # Returns true when done with the line, false if it should be retried
  private def publish_line(session, line, exchange, routing_key, publish_confirm, props) : Bool
    if publish_confirm
      confirmed = session.channel.basic_publish_confirm line, exchange, routing_key, props: props
      confirmed || session.usable? # not confirmed because the connection was lost
    else
      session.channel.basic_publish line, exchange, routing_key, props: props
      true
    end
  rescue ex
    # Without confirms the close was caused by an earlier line, not this one
    rejected = publish_confirm && session.rejected?
    skip = rejected || !connection_error?(ex)
    STDERR.puts "#{"Skipping message: " if skip}#{error_message(ex)}"
    session.discard
    skip
  end

  # Anything else, e.g. a too long routing key, fails the same way on every retry
  private def connection_error?(ex) : Bool
    case cause = ex.cause || ex
    when IO::Error, OpenSSL::Error, AMQP::Client::Error then true
    else                                                     false
    end
  end

  private def error_message(ex) : String
    ex.message || ex.cause.try(&.message) || ex.class.name
  end

  private def connect_producer(exchange, exchange_type, on_drop) : ProducerSession
    session = ProducerSession.new(@client.connect, on_drop)
    begin
      session.open_channel
      open_channel_declare_exchange(session.connection, exchange, exchange_type)
      raise AMQP::Client::Error.new("Connection closed during setup") unless session.usable?
      session
    rescue ex
      session.discard
      raise ex
    end
  end

  # A connection and its publishing channel, and whether they are still usable
  private class ProducerSession
    # Server errors that aren't caused by the published message, or that a
    # reconnect can solve (not-found, as the exchange is declared again)
    RETRYABLE_CODES = {
      320_u16, # connection-forced
      404_u16, # not-found
      506_u16, # resource-error
      541_u16, # internal-error
    }

    getter connection : AMQP::Client::Connection
    getter! channel : AMQP::Client::Channel
    @lost = false
    @close_code : UInt16?

    def initialize(@connection, @on_drop : ->)
      @connection.on_disconnect { |ex| lost(ex.message) }
      @connection.on_close { |code, text| lost("Connection closed by server: #{text} (code #{code})", code) }
    end

    def open_channel
      @channel = ch = @connection.channel
      ch.on_close { |code, text| lost("Channel closed by server: #{text} (code #{code})", code) }
    end

    def usable? : Bool
      !@lost && !@connection.closed? && !channel.closed?
    end

    # Closed by the server with an error that a retry would trigger again
    def rejected? : Bool
      (code = @close_code) ? !RETRYABLE_CODES.includes?(code) : false
    end

    def close
      @connection.close
    rescue ex
      STDERR.puts ex.message
    end

    # Close without waiting for the server, which might not be responding
    def discard
      @lost = true
      @connection.close(no_wait: true)
    rescue
      # already broken
    end

    private def lost(message, code = nil)
      return if @lost
      @lost = true
      @close_code = code
      STDERR.puts message
      @on_drop.call
    end
  end

  def consume(exchange_name : String, routing_key : String?, queue_name : String?, queue_type : String, format : String, offset = nil, output_dir : String? = nil)
    routing_key ||= ""
    queue_name ||= ""

    if output_dir
      Dir.mkdir(output_dir) unless Dir.exists?(output_dir)
    end

    loop do
      connection = @client.connect
      q = case queue_type
          when "stream"
            stream_queue(connection, queue_name)
          when "quorum"
            quorum_queue(connection, queue_name)
          else
            queue(connection, queue_name)
          end
      unless exchange_name.empty? && routing_key.empty?
        q.bind(exchange_name, routing_key)
      end
      args = AMQP::Client::Arguments.new
      args["x-stream-offset"] = offset if offset
      q.subscribe(block: true, no_ack: false, args: args) do |msg|
        if output_dir
          write_message_to_file(msg, output_dir)
        else
          format_output(STDOUT, format, msg)
        end
        msg.ack
      end
    rescue ex
      STDERR.puts ex.message
      sleep 2.seconds
    end
  end

  def rpc(exchange : String, routing_key : String, exchange_type : String, format : String)
    IO::FileDescriptor.set_blocking(STDIN.fd, false)
    loop do
      connection = @client.connect
      channel = connection.channel
      open_channel_declare_exchange(connection, exchange, exchange_type)
      channel.basic_consume("amq.rabbitmq.reply-to") do |msg|
        format_output(STDOUT, format, msg)
      end
      props = AMQP::Client::Properties.new(reply_to: "amq.rabbitmq.reply-to")
      while line = STDIN.gets
        channel.basic_publish line, exchange, routing_key, props: props
      end
      sleep 1.seconds # wait for the last reply
      connection.close
      break
    rescue ex
      STDERR.puts ex.message
      sleep 2.seconds
    end
  end

  private def queue(connection, name)
    channel = connection.channel
    channel.queue(name, auto_delete: true)
  rescue
    channel = connection.channel
    channel.prefetch 10
    channel.queue(name, passive: true)
  end

  private def stream_queue(connection, name)
    args = AMQP::Client::Arguments.new({
      "x-queue-type": "stream",
    })
    channel = connection.channel
    channel.prefetch 10
    channel.queue(name, auto_delete: false, args: args)
  end

  private def quorum_queue(connection, name)
    args = AMQP::Client::Arguments.new({
      "x-queue-type": "quorum",
    })
    channel = connection.channel
    channel.queue(name, auto_delete: false, args: args)
  end

  private def open_channel_declare_exchange(connection, exchange, exchange_type)
    return if exchange == ""
    channel = connection.channel
    channel.exchange_declare exchange, exchange_type, passive: true
    channel
  rescue
    channel = connection.channel
    channel.exchange_declare exchange, exchange_type, passive: false
    channel
  end

  private def decode_payload(msg, io)
    case msg.properties.content_encoding
    when "deflate"
      Compress::Deflate::Reader.open(msg.body_io) do |r|
        IO.copy(r, io)
      end
    when "gzip"
      Compress::Gzip::Reader.open(msg.body_io) do |r|
        IO.copy(r, io)
      end
    else
      IO.copy(msg.body_io, io)
    end
  end

  def print_headers(io, headers)
    headers.each do |k, v|
      io << k << "="
      if v.is_a?(AMQ::Protocol::Table)
        v.inspect(io)
      else
        io << v
      end
      io << "\n"
    end
  end

  private def write_message_to_file(msg, dir_path : String)
    # use message ID if available, or correlation ID, otherwise use timestamp
    msg_id = msg.properties.message_id || msg.properties.correlation_id || "#{Time.utc.to_unix_ns}"

    # get appropriate extension based on message properties
    extension = guess_extension(msg.properties.content_type, msg.properties.content_encoding)

    file_path = File.join(dir_path, "#{msg_id}#{extension}")

    File.open(file_path, "w") do |file|
      decode_payload(msg, file)
    end

    STDOUT.puts "#{file_path}"
  end

  private def guess_extension(content_type : String?, content_encoding : String? = nil) : String
    # content_type is preferred over content_encoding
    if content_type
      extensions = MIME.extensions(content_type)
      return "#{extensions.first}" unless extensions.empty?
    end

    if content_encoding == "gzip" || content_encoding == "deflate"
      return ".bin"
    end

    # or maybe its plain text
    return ".txt"
  end

  private def format_output(io, format_str, msg)
    io.sync = false
    match = false
    escape = false
    Char::Reader.new(format_str).each do |c|
      if c == '%'
        match = true
      elsif match
        case c
        when 's'
          decode_payload(msg, io)
        when 'e'
          io << msg.exchange
        when 'r'
          io << msg.routing_key
        when 'h'
          if headers = msg.properties.headers
            print_headers(io, headers)
          end
        when 't'
          io << msg.properties.content_type
        when '%'
          io << '%'
        else
          raise "Invalid substitution argument '%#{c}'"
        end
        match = false
      elsif c == '\\'
        escape = true
      elsif escape
        case c
        when 'n'
          io << '\n'
        when 't'
          io << '\t'
        else
          raise "Invalid escape character '\#{c}'"
        end
        escape = false
      else
        io << c
      end
    end
    io.flush
  end
end
