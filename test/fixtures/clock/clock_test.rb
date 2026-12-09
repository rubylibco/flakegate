# frozen_string_literal: true

# Fixtures for the travel condition and seed replay. They live under
# test/fixtures, so `rake test` skips them; the runner tests run them by path.

require "minitest"
require "date"

class ClockTest < Minitest::Test
  # test_minute_later_is_today fails in the last minute of the day.
  def test_minute_later_is_today
    assert_equal Date.today, (Time.now + 60).to_date, "a minute from now is tomorrow"
  end

  # test_frozen_date controls the date it checks.
  def test_frozen_date
    day = Date.new(2026, 1, 15)
    assert_equal 15, (day >> 1).day
  end

  # test_random_zero fails when its random number is 0, 1 run in 8.
  def test_random_zero
    refute_equal 0, rand(8), "drew 0"
  end
end
