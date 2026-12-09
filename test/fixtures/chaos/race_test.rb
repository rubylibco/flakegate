# frozen_string_literal: true

# Fixtures for the chaos condition. They live under test/fixtures, so `rake
# test` skips them; the runner tests run them by path.

require "minitest"

class RaceTest < Minitest::Test
  # test_counter_race reads, adds and writes without a lock: it passes unless
  # a thread switch falls between the read and the write.
  def test_counter_race
    n = [0]
    Array.new(2) do
      Thread.new do
        500.times do
          v = n[0]
          v += 1
          n[0] = v
        end
      end
    end.each(&:join)
    assert_equal 1000, n[0]
  end

  def test_locked_counter
    lock = Mutex.new
    n = 0
    Array.new(2) { Thread.new { 500.times { lock.synchronize { n += 1 } } } }.each(&:join)
    assert_equal 1000, n
  end
end
