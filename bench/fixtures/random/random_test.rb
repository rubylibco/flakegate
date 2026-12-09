# frozen_string_literal: true

# Randomness: generated data that is rarely invalid.

require "minitest"

class RandomTest < Minitest::Test
  # test_random_quantity fails when the generated quantity is 0, 1 run in 200.
  def test_random_quantity
    quantity = rand(200)
    assert_operator quantity, :>, 0, "quantity must be positive"
  end

  # test_random_names fails when two generated names collide.
  def test_random_names
    names = Array.new(3) { "user#{rand(400)}" }
    assert_equal 3, names.uniq.size, "duplicate name"
  end
end
