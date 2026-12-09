# frozen_string_literal: true

# Polluters and leaks: tests that pass but break others, or the process.

require "minitest"

module BenchConfig
  @mode = :normal
  class << self
    attr_accessor :mode
  end
end

class LeaksTest < Minitest::Test
  # test_sets_env leaves an env var set.
  def test_sets_env
    ENV["BENCH_FEATURE"] = "on"
  end

  # test_sets_mode leaves a setting changed.
  def test_sets_mode
    BenchConfig.mode = :fast
  end

  # test_leaks_thread leaves a thread running.
  def test_leaks_thread
    Thread.new { sleep }
  end

  # test_leaks_files opens a file every run and never closes it: with a low
  # limit on open files, the process runs out of them.
  def test_leaks_files
    (@@files ||= []) << File.open(__FILE__) # rubocop:disable Style/ClassVars
  end
end
