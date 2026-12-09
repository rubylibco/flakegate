# frozen_string_literal: true

# Async wait: the test waits a fixed time for work done on another thread.

require "minitest"

class AsyncTest < Minitest::Test
  # test_rare_slow_worker fails about 1 run in 50: the worker is rarely slow.
  def test_rare_slow_worker
    worker = Thread.new { sleep(rand(50).zero? ? 0.02 : 0.001) }
    flunk "worker did not finish within 10ms" unless worker.join(0.010)
  end

  # test_busy_worker does a fixed amount of work and gives it 4ms: it fails
  # when the machine is busy.
  def test_busy_worker
    worker = Thread.new { 20_000.times { |i| i * i } }
    flunk "worker did not finish within 4ms" unless worker.join(0.004)
  end

  # test_tight_timeout runs work that takes most of its deadline.
  def test_tight_timeout
    require "timeout"
    Timeout.timeout(0.02) { sleep 0.015 }
  end
end
