# frozen_string_literal: true

# A test that fails whenever it is the first to run in its process, as a
# spec counting queries does when the test transaction's lazy BEGIN on a
# second database lands inside the block it counts. Once anything has used
# the connection, it passes.

require "minitest"

# LazyConnection is set up on first use, which costs one extra query.
class LazyConnection
  def self.instance
    @instance ||= new
  end

  attr_reader :queries

  def initialize
    @queries = 0
    @begun = false
  end

  def query(_sql)
    unless @begun # the transaction's BEGIN, sent before the first query
      @begun = true
      @queries += 1
    end
    @queries += 1
  end
end

class ColdTest < Minitest::Test
  def test_counts_one_query
    before = LazyConnection.instance.queries
    LazyConnection.instance.query("SELECT 1")
    assert_equal 1, LazyConnection.instance.queries - before, "expected 1 query"
  end
end
