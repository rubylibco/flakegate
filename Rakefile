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

task default: %i[typecheck test]
