# frozen_string_literal: true

# Network: a fixed port, which fails when another run (a parallel CI job,
# another test) holds it.

require "minitest"
require "socket"

class PortTest < Minitest::Test
  def test_fixed_port
    server = TCPServer.new("127.0.0.1", 47_123)
    sleep 0.02
  ensure
    server&.close
  end
end
