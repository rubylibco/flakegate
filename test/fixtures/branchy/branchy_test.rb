# frozen_string_literal: true

# A fixture for finding where failing runs differ: test_branchy fails when
# pick takes its rare branch. It lives under test/fixtures, so `rake test`
# skips it; the runner tests run it by path.

require "minitest"

class BranchyTest < Minitest::Test
  def test_branchy
    assert_equal :ok, pick(rand(4))
  end

  def pick(n)
    if n.zero?
      :stale
    else
      :ok
    end
  end
end
