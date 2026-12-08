# frozen_string_literal: true

require "minitest"
require_relative "cache"

class VictimTest < Minitest::Test
  # test_victim assumes the cache starts empty.
  def test_victim
    assert_empty OrderCache, "cache not empty"
  end

  def test_c; end
  def test_d; end
  def test_e; end
end
