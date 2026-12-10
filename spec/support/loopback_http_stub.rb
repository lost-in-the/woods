# frozen_string_literal: true

require 'json'
require 'socket'

# A keep-alive HTTP/1.1 server on 127.0.0.1 for specs that need a real
# persistent connection. It answers requests in the order each connection
# sent them, and logs every request the moment it is read, even while an
# earlier reply on the same connection is still held back.
#
#   stub = LoopbackHttpStub.new { |verb, path, body| [label, json_payload] }
#   stub.hold_next!               # the next request's reply waits for release!
#   stub.drop_next!               # the next request is answered by closing the connection
#   stub.wait_for_requests(1)     # block until one request has been read
#   stub.log                      # => [[label, connection_number], ...]
#   stub.release!
#   stub.close
class LoopbackHttpStub # rubocop:disable Metrics/ClassLength
  # @return [Integer]
  attr_reader :port

  # @yieldparam verb [String]
  # @yieldparam path [String]
  # @yieldparam body [String]
  # @yieldreturn [Array(String, String)] a log label and the JSON reply body
  def initialize(&responder)
    @responder = responder
    @server = TCPServer.new('127.0.0.1', 0)
    @port = @server.addr[1]
    @mutex = Mutex.new
    @changed = ConditionVariable.new
    @log = []
    @connections = 0
    @armed = []
    @released = Queue.new
    @threads = []
    @acceptor = Thread.new { accept_loop }
  end

  # @return [Array<Array(String, Integer)>] label and connection number per request read
  def log
    @mutex.synchronize { @log.dup }
  end

  # The next request read is answered only after {#release!}.
  def hold_next!
    @mutex.synchronize { @armed << :hold }
  end

  # The next request read is answered, after {#release!}, by closing its
  # connection without a reply.
  def drop_next!
    @mutex.synchronize { @armed << :drop }
  end

  # Let one held or dropped request go.
  def release!
    @released << true
  end

  # @param count [Integer]
  # @param timeout [Numeric]
  # @return [Boolean] whether that many requests have been read in time
  def wait_for_requests(count, timeout: 5)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
    @mutex.synchronize do
      until @log.size >= count
        left = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
        return false unless left.positive?

        @changed.wait(@mutex, left)
      end
      true
    end
  end

  def close
    10.times { @released << true }
    @server.close
    (@threads + [@acceptor]).each { |thread| thread.kill.join(1) }
  end

  private

  def accept_loop
    loop do
      socket = @server.accept
      number = @mutex.synchronize { @connections += 1 }
      @threads << Thread.new { serve(socket, number) }
    end
  rescue IOError, SystemCallError
    nil
  end

  # Reads requests continuously while a writer answers them in order, so a
  # request sent behind a held one is still seen.
  def serve(socket, number)
    replies = Queue.new
    writer = Thread.new { write_replies(socket, replies) }
    while (request = read_request(socket))
      verb, path, body = request
      label, payload = @responder.call(verb, path, body)
      mode = @mutex.synchronize do
        @log << [label, number]
        @changed.broadcast
        @armed.shift
      end
      replies << [mode, payload]
    end
  rescue IOError, SystemCallError
    nil
  ensure
    replies << nil
    writer&.join(5)
    socket.close unless socket.closed?
  end

  def write_replies(socket, replies)
    while (reply = replies.pop)
      mode, payload = reply
      @released.pop if mode
      if mode == :drop
        socket.close
        break
      end
      socket.write("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n" \
                   "Content-Length: #{payload.bytesize}\r\nConnection: keep-alive\r\n\r\n#{payload}")
    end
  rescue IOError, SystemCallError
    nil
  end

  def read_request(socket)
    line = socket.gets("\r\n") or return nil
    headers = read_headers(socket)
    verb, path = line.split(' ', 3)
    length = headers.fetch('content-length', '0').to_i
    body = read_body(socket, length)
    return nil if body.nil?

    [verb, path, body]
  end

  def read_headers(socket)
    headers = {}
    while (header = socket.gets("\r\n")) && header != "\r\n"
      key, value = header.split(':', 2)
      headers[key.downcase] = value.strip
    end
    headers
  end

  def read_body(socket, length)
    return '' unless length.positive?

    body = socket.read(length)
    body && body.bytesize == length ? body : nil
  end
end
