# frozen_string_literal: true

# Fixtures for the pair condition and the network report. They live under
# test/fixtures, so `rake test` skips them; the runner tests run them by path.

require "minitest"
require "socket"

class SharedTest < Minitest::Test
  # test_fixed_port holds a fixed port for a moment: two copies collide.
  def test_fixed_port
    server = TCPServer.new("127.0.0.1", 47_124)
    sleep 0.02
  ensure
    server&.close
  end

  # test_any_port lets the OS pick: two copies never collide.
  def test_any_port
    server = TCPServer.new("127.0.0.1", 0)
    sleep 0.02
  ensure
    server&.close
  end

  # test_connects_out tries a host beyond this machine; it passes offline too.
  def test_connects_out
    TCPSocket.new("example.com", 80, connect_timeout: 0.3).close
  rescue StandardError
    nil
  end

  # test_connects_local connects to this machine only.
  def test_connects_local
    server = TCPServer.new("127.0.0.1", 0)
    TCPSocket.new("localhost", server.addr[1]).close
  ensure
    server&.close
  end
end
