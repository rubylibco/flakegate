# frozen_string_literal: true

# Fixtures for the order check: VictimTest#test_victim (victim_test.rb)
# passes on its own, and fails whenever PolluterTest#test_polluter has run
# before it in the same process. They live under test/fixtures, so `rake
# test` skips them; the order tests run them by path.

require "minitest"
require_relative "cache"

class PolluterTest < Minitest::Test
  # test_polluter leaves an entry in the shared cache and does not remove it.
  def test_polluter
    OrderCache["user"] = "admin"
  end

  def test_a; end
  def test_b; end
end
