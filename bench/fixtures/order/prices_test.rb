# frozen_string_literal: true

require "minitest"
require_relative "store"

class PricesTest < Minitest::Test
  def test_discount
    BenchStore.discount = 0.9
  end

  def test_unrelated; end
end
