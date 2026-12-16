# frozen_string_literal: true

# Fixtures for the pair condition and the network report. They live under
# test/fixtures, so `rake test` skips them; the runner tests run them by path.

require "minitest"
require "socket"
require "tmpdir"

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

  # test_fixed_file writes and reads back a file with a fixed name: two
  # copies overwrite each other's.
  def test_fixed_file = round_trip(File.join(Dir.tmpdir, "flakegate-pair-fixed"))

  # test_env_file names its file by TEST_ENV_NUMBER, as parallel_tests
  # advises: each copy has its own.
  def test_env_file = round_trip(File.join(Dir.tmpdir, "flakegate-pair-#{ENV.fetch("TEST_ENV_NUMBER", "")}"))

  # test_needs_database stands in for a test of an app whose second test
  # database was never created.
  def test_needs_database
    raise %(ActiveRecord::NoDatabaseError: database "app_test#{ENV["TEST_ENV_NUMBER"]}" does not exist) if ENV["TEST_ENV_NUMBER"].to_i >= 2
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

  private

  def round_trip(path)
    10.times do
      mine = "#{Process.pid}-#{rand}"
      File.write(path, mine)
      sleep 0.002
      assert_equal mine, File.read(path)
    end
  end
end
