# frozen_string_literal: true

# Fixtures for the unordered condition. They live under test/fixtures, so
# `rake test` skips them; the runner tests run them by path.

require "minitest"
require "tmpdir"

class ListingTest < Minitest::Test
  # test_first_entry assumes Dir.children lists in name order.
  def test_first_entry
    Dir.mktmpdir do |dir|
      %w[a b c d e].each { |n| File.write(File.join(dir, n), "") }
      assert_equal "a", Dir.children(dir).first, "listed out of order"
    end
  end

  # test_sorted sorts first; Dir.mktmpdir's cleanup lists with encoding: too.
  def test_sorted
    Dir.mktmpdir do |dir|
      %w[c a b].each { |n| File.write(File.join(dir, n), "") }
      assert_equal %w[a b c], Dir.children(dir).sort
      assert_equal %w[a b c], Dir.children(dir, encoding: "UTF-8").sort
    end
  end
end
