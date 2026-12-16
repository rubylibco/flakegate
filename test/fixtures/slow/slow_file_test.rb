# frozen_string_literal: true

# A fixture with one slow test, so a run of the whole file takes far longer
# than a run of its fast test alone, for the budget tests.

require "minitest"

class SlowFileTest < Minitest::Test
  def test_fast
    sleep 0.005
  end

  def test_slow
    sleep 1.2
  end
end
