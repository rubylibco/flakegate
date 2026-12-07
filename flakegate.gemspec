# frozen_string_literal: true

require_relative "lib/flakegate/version"

Gem::Specification.new do |spec|
  spec.name = "flakegate"
  spec.version = Flakegate::VERSION
  spec.authors = ["Gourav Gupta"]
  spec.summary = "Catch flaky Ruby tests in the pull request that adds them, before they merge."
  spec.description = "flakegate finds the RSpec and Minitest tests a branch affects, runs them " \
                     "many times within a time budget, and reports which ones are flaky, with a likely cause."
  spec.homepage = "https://github.com/rubylibco/flakegate"
  spec.license = "MIT"
  spec.required_ruby_version = ">= 3.3"

  spec.metadata["source_code_uri"] = spec.homepage
  spec.metadata["rubygems_mfa_required"] = "true"

  spec.files = Dir["lib/**/*.rb", "exe/*", "LICENSE", "README.md"]
  spec.bindir = "exe"
  spec.executables = ["flakegate"]
  spec.require_paths = ["lib"]

  spec.add_dependency "prism", ">= 1.0"
  spec.add_dependency "sorbet-runtime", ">= 0.5"
end
