# frozen_string_literal: true

# Stable controls: tests that touch the same risky APIs correctly. Any
# finding here is a false positive.

require "minitest"
require "socket"
require "tmpdir"

class StableTest < Minitest::Test
  def test_joins_worker
    worker = Thread.new { sleep 0.001 }
    worker.join
    refute worker.alive?
  end

  def test_sorted_listing
    Dir.mktmpdir do |dir|
      %w[c a b].each { |n| File.write(File.join(dir, n), "") }
      assert_equal %w[a b c], Dir.children(dir).sort
    end
  end

  def test_ephemeral_port
    server = TCPServer.new("127.0.0.1", 0)
    assert_operator server.addr[1], :>, 0
  ensure
    server&.close
  end

  def test_own_tmpdir
    Dir.mktmpdir { |dir| File.write(File.join(dir, "x"), "1") }
  end

  def test_restores_env
    ENV["BENCH_STABLE"] = "1"
  ensure
    ENV.delete("BENCH_STABLE")
  end

  def test_synchronized_counter
    lock = Mutex.new
    n = 0
    Array.new(2) { Thread.new { 500.times { lock.synchronize { n += 1 } } } }.each(&:join)
    assert_equal 1000, n
  end

  def test_slow_but_stable
    sleep 0.005
  end
end
