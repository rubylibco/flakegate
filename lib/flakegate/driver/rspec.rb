# typed: true
# frozen_string_literal: true

# The RSpec driver runs inside the project's own test process, started by
# Flakegate::Runner. It boots RSpec once (reading .rspec, so spec_helper and
# the app load once) and reruns the examples asked for many times, reloading
# the spec file for each run as RSpec.clear_examples allows, and writes one
# JSON event per run to $FLAKEGATE_EVENTS. It uses only Ruby's standard
# library and RSpec, since the project's bundle may not have flakegate's gems,
# and it runs on the project's Ruby, so it keeps to what Ruby 2.6 has.
#
# Examples are named by a line in them, as `rspec FILE:LINE` takes it, or by
# an RSpec id such as "[1:2]".

require_relative "events"
require "stringio"

args = Flakegate::Driver.args
events = Flakegate::Driver::Events.new
file = args.fetch("file")
%w[lib spec].each { |d| $LOAD_PATH.unshift(File.expand_path(d)) }

require "rspec/core"

# Collector hears each example finish.
class FlakegateCollector
  attr_reader :finished

  def initialize
    @finished = []
  end

  def example_passed(n)
    @finished << [n.example, :pass]
  end

  def example_failed(n)
    @finished << [n.example, :fail]
  end

  def example_pending(n)
    @finished << [n.example, :skip]
  end
end

NULL_OUT = File.open(File::NULL, "w")

# Command-line options are applied with RSpec.configuration.force, which keeps
# them in @preferred_options above anything set later; RSpec.clear_examples
# does not reset them. Each run restores them as they were before the first,
# so one run's --dry-run or --seed does not carry into the next.
BASE_OPTIONS = RSpec.configuration.instance_variable_get(:@preferred_options).dup

# run_rspec runs RSpec in this process with argv, as `rspec ARGV` would, and
# returns the examples that finished with how. It exits if the files do not load.
run_rspec = lambda do |argv, events|
  RSpec.clear_examples
  RSpec.configuration.instance_variable_set(:@preferred_options, BASE_OPTIONS.dup)
  err = StringIO.new
  runner = RSpec::Core::Runner.new(RSpec::Core::ConfigurationOptions.new(argv))
  runner.setup(err, NULL_OUT)
  if RSpec.world.wants_to_quit || (RSpec.world.respond_to?(:rspec_is_quitting) && RSpec.world.rspec_is_quitting)
    events.error("loading #{argv.first}: #{err.string.strip}")
    exit 3
  end
  collector = FlakegateCollector.new
  RSpec.configuration.reporter.register_listener(collector, :example_passed, :example_failed, :example_pending)
  runner.run_specs(RSpec.world.ordered_example_groups)
  collector.finished
end

# Find the examples each test names: one, or every example declared on the
# line, as `it` in a loop declares them.
wanted = Hash.new { |h, k| h[k] = [] } # example id => tests as given
args.fetch("tests").each do |test|
  where = test.start_with?("[") ? "#{file}#{test}" : "#{file}:#{test}"
  found = run_rspec.call([where, "--dry-run"], events).map(&:first).uniq(&:id)
  lines = found.map { |e| e.metadata[:line_number] }.uniq
  if found.size == 1 || (found.size > 1 && lines.size == 1)
    found.each { |e| wanted[e.id] << test }
    name = found.first.full_description
    name += " and #{found.size - 1} more on line #{lines.first}" if found.size > 1
    events.emit("event" => "found", "test" => test, "name" => name)
  elsif found.empty?
    events.emit("event" => "missing", "test" => test, "why" => "no example there")
  else
    why = "names #{found.size} examples; give the line of one: #{found.first(5).map(&:location).join(", ")}"
    events.emit("event" => "missing", "test" => test, "why" => why)
  end
end
exit 0 if args["mode"] == "list" || wanted.empty?

wanted.default_proc = nil

root = "#{Dir.pwd}/"
failure_output = lambda do |example|
  e = example.exception
  return ["failed with no exception"] unless e

  lines = e.message.to_s.lines.map(&:rstrip).reject(&:empty?)
  lines = [e.class.name] if lines.empty?
  where = Array(e.backtrace).find { |l| l.start_with?(root, "./", "spec/") && !l.include?("/gems/") }
  lines[0] = "#{where.delete_prefix(root).sub(/:in .*/, "")}: #{lines[0]}" if where
  lines
end

seed = args.fetch("seed").to_i
started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
args.fetch("count").times do |i|
  run_seed = (seed + i) % 0xFFFF
  srand run_seed
  argv = args["scope"] == "file" ? [file, "--seed", run_seed.to_s] : [*wanted.keys, "--order", "defined"]
  run_rspec.call(argv, events).each do |example, outcome|
    output = failure_output.call(example) if outcome == :fail
    wanted.fetch(example.id, []).each do |test|
      ev = { "event" => outcome.to_s, "test" => test }
      ev.merge!("seed" => run_seed, "output" => output) if outcome == :fail
      events.emit(ev)
    end
  end
end
# The time the runs took, without loading: the runner budgets by it.
events.emit("event" => "timing", "seconds" => Process.clock_gettime(Process::CLOCK_MONOTONIC) - started)
