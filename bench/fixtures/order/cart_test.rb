# frozen_string_literal: true

# Test order: CartTest#test_total_starts_at_zero fails after
# PricesTest#test_discount (prices_test.rb), which leaves a setting behind;
# and after CartTest#test_adds within this file.

require "minitest"
require_relative "store"

class CartTest < Minitest::Test
  def test_adds
    BenchStore.items << :apple
  end

  def test_total_starts_at_zero
    assert_empty BenchStore.items, "expected 0 items"
    assert_equal 1.0, BenchStore.discount, "unexpected discount"
  end
end
