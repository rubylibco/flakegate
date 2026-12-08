# frozen_string_literal: true

# Fixtures for the time zone condition. They live under test/fixtures, so
# `rake test` skips them; the runner tests run them by path, with TZ=UTC.

require "minitest"
require "date"

class DatesTest < Minitest::Test
  # test_today_is_utc mixes the local date with UTC's, like code that
  # compares Date.today with Time.now.utc.to_date (or Time.zone.today in a
  # Rails app in UTC): it passes only while the two dates agree.
  def test_today_is_utc
    assert_equal Time.now.utc.to_date, Date.today, "the local date is not UTC's"
  end
end
