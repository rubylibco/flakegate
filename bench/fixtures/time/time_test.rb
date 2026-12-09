# frozen_string_literal: true

# Time: tests that pass or fail depending on the zone or the day they run.

require "minitest"
require "date"

class TimeTest < Minitest::Test
  # test_today_is_utc fails when the local date differs from UTC's.
  def test_today_is_utc
    assert_equal Time.now.utc.to_date, Date.today, "the local date is not UTC's"
  end

  # test_next_month_same_day fails on days the next month does not have (the 29th to 31st).
  def test_next_month_same_day
    today = Date.today
    assert_equal today.day, (today >> 1).day, "next month has no day #{today.day}"
  end

  # test_within_today fails in the last minute of the day.
  def test_within_today
    now = Time.now
    later = now + 60
    assert_equal now.to_date, later.to_date, "a minute from now is tomorrow"
  end
end
