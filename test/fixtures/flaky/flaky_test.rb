# frozen_string_literal: true

# Test fixtures for the runner. They live under test/fixtures, so the test
# task skips them; the runner tests run them by path.

require "minitest/autorun"

class FlakyTest < Minitest::Test
  # test_foo is flaky on purpose: a worker sleeps 0-11 ms but the test waits
  # only 10 ms, so it fails about 1 run in 6, like a real timing race.
  def test_foo
    worker = Thread.new { sleep(rand(12) / 1000.0) }
    flunk "worker did not finish within 10ms" unless worker.join(0.010)
  end

  # test_stable always passes.
  def test_stable
    assert_equal 2, 1 + 1, "math is broken"
  end

  # test_skip skips itself, like a test that needs an env var or another OS.
  def test_skip
    skip "needs INTEG_TESTS"
  end
end

# OrderTest's tests depend on their order: test_reads_empty fails when it runs
# after test_writes, which leaves a global behind.
class OrderTest < Minitest::Test
  $orders = [] # rubocop:disable Style/GlobalVars

  def test_writes
    $orders << 1 # rubocop:disable Style/GlobalVars
  end

  def test_reads_empty
    assert_empty $orders, "expected 0 items" # rubocop:disable Style/GlobalVars
  end
end

# LoopTest's tests are made in a loop, all from one line.
class LoopTest < Minitest::Test
  %w[a b c].each do |k|
    define_method("test_kind_#{k}") { assert k }
  end
end
