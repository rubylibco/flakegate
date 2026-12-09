# frozen_string_literal: true

# A fixture whose runs take a known time, for the budget tests. It lives under
# test/fixtures, so `rake test` skips it; the runner tests run it by path.

require "minitest"

class SlowTest < Minitest::Test
  def test_a
    sleep 0.01
  end

  def test_b
    sleep 0.01
  end
end
