# frozen_string_literal: true

# Fixtures for the thread leak check. They live under test/fixtures, so
# `rake test` skips them; the runner tests run them by path.

require "minitest"

class LeakyTest < Minitest::Test
  # BLOCK is never closed, so a thread waiting on it never ends.
  BLOCK = Queue.new

  # test_leaks passes, but leaves a thread running every run.
  def test_leaks
    start_worker
  end

  def start_worker
    Thread.new { BLOCK.pop }
  end

  # test_finishes_late leaves a thread that ends 50ms after the test does.
  # It is still finishing, not leaked, so it must not be reported.
  def test_finishes_late
    Thread.new { sleep 0.05 }
  end

  # test_clean waits for the thread it starts.
  def test_clean
    Thread.new { 1 + 1 }.join
  end
end
