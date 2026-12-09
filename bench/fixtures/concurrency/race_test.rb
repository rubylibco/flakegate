# frozen_string_literal: true

# Concurrency: an unsynchronized read-modify-write. Ruby's GVL switches
# threads rarely, so it almost never fails unless the scheduling changes.

require "minitest"

class RaceTest < Minitest::Test
  class Counter
    attr_reader :n

    def initialize
      @n = 0
    end

    def bump
      v = @n
      v += 1
      @n = v
    end
  end

  def test_counter_race
    c = Counter.new
    Array.new(2) { Thread.new { 500.times { c.bump } } }.each(&:join)
    assert_equal 1000, c.n
  end
end
