# frozen_string_literal: true

# Fixtures for the check for shared state a test leaves changed. They live
# under test/fixtures, so `rake test` skips them; the runner tests run them
# by path.

require "minitest"
require_relative "framework"

# StateSettings is class-level state, as an app's settings or caches are.
class StateSettings
  @@tax = 0.2 # rubocop:disable Style/ClassVars
  @mode = :normal
  PRICES = {} # rubocop:disable Style/MutableConstant

  class << self
    attr_accessor :mode

    def tax=(value)
      @@tax = value # rubocop:disable Style/ClassVars
    end

    def cached
      @cached ||= {}
    end
  end
end

$state_flag = false # rubocop:disable Style/GlobalVars

# StateModel is a class the framework keeps its own state on.
class StateModel; end
StateFramework.cold(StateModel)

class StateTest < Minitest::Test
  def test_sets_env
    ENV["FLAKEGATE_FIXTURE_FLAG"] = "on"
  end

  def test_sets_class_variable
    StateSettings.tax = 0.25
  end

  def test_sets_class_instance_variable
    StateSettings.mode = :fast
  end

  def test_fills_constant
    StateSettings::PRICES["apple"] = 1
  end

  def test_sets_global
    $state_flag = true # rubocop:disable Style/GlobalVars
  end

  # test_freezes_time stubs Time.now, as travel_to does, and never undoes it.
  def test_freezes_time
    t = Time.at(0)
    Time.define_singleton_method(:now) { t }
  end

  # test_warms_up leaves the framework's state on an app class changed,
  # which is warm-up, not state the test leaked.
  def test_warms_up
    StateFramework.warm(StateModel)
  end

  # test_memoizes sets a cache on first use: not a change to report.
  def test_memoizes
    StateSettings.cached[:a] = 1
  end

  # test_restores changes state and puts it back.
  def test_restores
    was = StateSettings.mode
    StateSettings.mode = :slow
    ENV["FLAKEGATE_FIXTURE_FLAG"] = "on"
  ensure
    StateSettings.mode = was
    ENV.delete("FLAKEGATE_FIXTURE_FLAG")
  end
end
