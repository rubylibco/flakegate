# typed: true
# frozen_string_literal: true

# The Minitest driver runs inside the project's own test process, started by
# Flakegate::Runner. It loads one test file once and runs the tests asked for
# many times, writing one JSON event per run to $FLAKEGATE_EVENTS. It uses
# only Ruby's standard library and Minitest, since the project's bundle may
# not have flakegate's gems, and it runs on the project's Ruby, so it keeps to
# what Ruby 2.6 has.
#
# Tests are named by the line of their `def test_...` or `test "..." do`, by
# method name ("test_total"), or by class and name ("OrderTest#test_total").

require_relative "events"

args = Flakegate::Driver.args
events = Flakegate::Driver::Events.new
file = File.expand_path(args.fetch("file"))
%w[lib test].each { |d| $LOAD_PATH.unshift(File.expand_path(d)) }

require "minitest"
# Loading the file with minitest/autorun would run every test at exit; this driver runs them instead.
Minitest.class_variable_set(:@@installed_at_exit, true)

begin
  load file
rescue Exception => e # rubocop:disable Lint/RescueException
  events.error("loading #{args["file"]}: #{e.class}: #{e.message}\n#{Array(e.backtrace).first(5).join("\n")}")
  exit 3
end

# The tests defined in the file, in order: [class, method name, line].
defined = Minitest::Runnable.runnables.flat_map do |klass|
  next [] unless klass.respond_to?(:methods_matching)

  klass.methods_matching(/\Atest_/).map do |m|
    path, line = klass.instance_method(m).source_location
    [klass, m, line] if path && File.expand_path(path) == file
  end.compact
end
defined.sort_by! { |klass, m, line| [line, klass.name.to_s, m] }

# resolve finds the tests a name stands for, or says why it cannot. A line
# names one test, or every test defined on it, as define_method in a loop does.
resolve = lambda do |test|
  matches =
    if test.match?(/\A\d+\z/)
      line = test.to_i
      # The test whose definition starts on the line, else the last one before it.
      exact = defined.select { |_, _, l| l == line }
      exact.empty? ? defined.select { |_, _, l| l <= line }.last(1) : exact
    elsif test.include?("#")
      defined.select { |k, m, _| "#{k.name}##{m}" == test }
    else
      name = test.start_with?("test_") ? test : "test_#{test.gsub(/\s+/, "_")}"
      defined.select { |_, m, _| m == name }
    end
  if matches.size > 1 && matches.map { |_, _, l| l }.uniq.size == 1
    [matches, nil]
  elsif matches.size == 1
    [matches, nil]
  elsif matches.empty?
    [nil, "no test there"]
  else
    [nil, "names #{matches.size} tests: #{matches.map { |k, m, _| "#{k.name}##{m}" }.join(", ")}"]
  end
end

wanted = Hash.new { |h, k| h[k] = [] } # "Class#method" => tests as given
args.fetch("tests").each do |test|
  found, why = resolve.call(test)
  if found
    found.each { |klass, m, _| wanted["#{klass.name}##{m}"] << test }
    klass, m, line = found.first
    name = "#{klass.name}##{m}"
    name += " and #{found.size - 1} more defined on line #{line}" if found.size > 1
    events.emit("event" => "found", "test" => test, "name" => name)
  else
    events.emit("event" => "missing", "test" => test, "why" => why)
  end
end
exit 0 if args["mode"] == "list"

wanted.default_proc = nil

report = lambda do |klass, m, result, seed|
  tests = wanted.fetch("#{klass.name}##{m}", [])
  return if tests.empty?

  if result.skipped?
    tests.each { |test| events.emit("event" => "skip", "test" => test) }
  elsif result.passed?
    tests.each { |test| events.emit("event" => "pass", "test" => test) }
  else
    output = result.failures.flat_map do |f|
      lines = f.message.to_s.lines.map(&:rstrip).reject(&:empty?)
      lines[0] = "#{f.location.sub(%r{\A#{Regexp.escape(Dir.pwd)}/}, "")}: #{lines[0]}" if lines.any? && f.respond_to?(:location)
      lines
    end
    tests.each { |test| events.emit("event" => "fail", "test" => test, "seed" => seed, "output" => output) }
  end
end

seed = args.fetch("seed").to_i
started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
args.fetch("count").times do |i|
  run_seed = (seed + i) % 0xFFFF
  Minitest.seed = run_seed if Minitest.respond_to?(:seed=) # older Minitest has no seed to set
  srand run_seed
  if args["scope"] == "file"
    # The order `ruby FILE --seed SEED` runs the file's tests in, as Minitest.run_all_suites picks it.
    suites = Minitest::Runnable.runnables.shuffle
    parallel, serial = suites.partition { |s| s.respond_to?(:run_order) && s.run_order == :parallel }
    (serial + parallel).each do |klass|
      next unless klass.respond_to?(:runnable_methods)

      klass.runnable_methods.each do |m|
        path, = klass.instance_method(m).source_location
        next unless path && File.expand_path(path) == file

        report.call(klass, m, klass.new(m).run, run_seed)
      end
    end
  else
    defined.each do |klass, m, _|
      report.call(klass, m, klass.new(m).run, run_seed) if wanted.key?("#{klass.name}##{m}")
    end
  end
end
# The time the runs took, without loading: the runner budgets by it.
events.emit("event" => "timing", "seconds" => Process.clock_gettime(Process::CLOCK_MONOTONIC) - started)
