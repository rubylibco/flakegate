# frozen_string_literal: true

require "rake/testtask"

# The fixtures under test/fixtures are run by the tests, not by this task.
Rake::TestTask.new(:test) do |t|
  t.libs << "test"
  t.test_files = FileList["test/*_test.rb"]
end

desc "Type-check with Sorbet"
task :typecheck do
  sh "bundle exec srb tc"
end

desc "Measure how many of the benchmark's flaky tests flakegate catches (BENCH_BUDGET, BENCH_ONLY)"
task :bench do
  args = ["-budget", ENV.fetch("BENCH_BUDGET", "10s")]
  args += ["-only", ENV["BENCH_ONLY"]] if ENV["BENCH_ONLY"]
  ruby "bench/run.rb", *args
end

task default: %i[typecheck test]
