# typed: true
# frozen_string_literal: true

$LOAD_PATH.unshift(File.expand_path("../lib", __dir__))
require "flakegate"
require "minitest/autorun"

ROOT = File.expand_path("..", __dir__)
FIXTURES = "test/fixtures"
