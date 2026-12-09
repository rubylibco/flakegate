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

  # test_starts_pool starts a thread on its first run and keeps it, as a
  # library's pool does. It is shared, not leaked, so it must not be reported.
  def test_starts_pool
    @@pool ||= Thread.new { BLOCK.pop }
  end

  # test_uses_named_pool leaves a thread named like one of concurrent-ruby's
  # pool threads. Ignored by name, it must not be reported.
  def test_uses_named_pool
    Thread.new { BLOCK.pop }.name = "fast-worker-1"
  end

  # test_opens_file opens a file every run and keeps it open.
  def test_opens_file
    (@@files ||= []) << File.open(__FILE__) # rubocop:disable Style/ClassVars
  end

  # test_reads_file opens a file and closes it.
  def test_reads_file
    File.open(__FILE__, &:readline)
  end

  # test_clean waits for the thread it starts.
  def test_clean
    Thread.new { 1 + 1 }.join
  end
end
