# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "stringio"

# Flakegate catches flaky Ruby tests in the pull request that adds them: it
# finds the RSpec and Minitest tests a change affects, runs them many times,
# and reports which ones are flaky and why.
module Flakegate; end

require_relative "flakegate/version"
require_relative "flakegate/shell"
require_relative "flakegate/failure"
require_relative "flakegate/workers" # before runner, whose options name it
require_relative "flakegate/runner"
require_relative "flakegate/order"
require_relative "flakegate/diagnose"
require_relative "flakegate/basecheck"
require_relative "flakegate/changes"
require_relative "flakegate/data_changes"
require_relative "flakegate/report"
require_relative "flakegate/flags"
require_relative "flakegate/cli"
