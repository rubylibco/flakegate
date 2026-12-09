# frozen_string_literal: true

# Unordered results: the test assumes an order the API does not promise.

require "minitest"
require "tmpdir"

class ListingTest < Minitest::Test
  # test_first_entry assumes Dir.children lists files in name order, which
  # holds on some file systems and not others.
  def test_first_entry
    Dir.mktmpdir do |dir|
      %w[c a b].each { |n| File.write(File.join(dir, n), "") }
      assert_equal "a", Dir.children(dir).first
    end
  end
end
