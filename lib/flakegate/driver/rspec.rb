# typed: true
# frozen_string_literal: true

# The RSpec driver: see serve.rb. It is started as
#
#   ruby rspec.rb '{"file":"spec/order_spec.rb","scope":"alone"}'
#
# or, to run every spec in a directory together, with "scope":"order" and the
# directory as "file".
#
# It boots RSpec once, reading .rspec, so spec_helper and the app load once,
# and reloads only the spec file for each run, as RSpec.clear_examples allows.
#
# Examples are named by a line in them, as `rspec FILE:LINE` takes it, by
# an RSpec id such as "[1:2]", or by their full description. A line names every example declared on it, as
# `it` in a loop declares them.

require_relative "serve"
require "stringio"

# FlakegateCollector hears each example finish.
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

# FlakegateRSpecAdapter runs one spec file's examples for Flakegate::Driver.serve.
class FlakegateRSpecAdapter
  NULL_OUT = File.open(File::NULL, "w")

  def initialize(file, scope, events)
    @file = file
    @scope = scope
    @events = events
    @root = "#{Dir.pwd}/"
    # Command-line options are applied with RSpec.configuration.force, which
    # keeps them in @preferred_options above anything set later, and
    # RSpec.clear_examples does not reset them. Each run restores them as they
    # were before the first, so one run's --dry-run or --seed does not carry
    # into the next.
    @base_options = RSpec.configuration.instance_variable_get(:@preferred_options).dup
  end

  # resolve looks test up in one dry run of the whole file, made once: a
  # dry run per test reloads the file each time, which for hundreds of tests
  # in a large file took most of half an hour. Only a line or id that names
  # no single example there (a group's line, a line inside an example) costs
  # a dry run of its own, as `rspec FILE:LINE` picks those.
  def resolve(test)
    found = if test.match?(/\A\d+\z/)
              at = all_examples.select { |e| e.metadata[:line_number] == test.to_i }
              at.empty? ? rspec(["#{@file}:#{test}", "--dry-run"]).map(&:first).uniq(&:id) : at
            elsif test.start_with?("[")
              at = all_examples.select { |e| "[#{e.metadata[:scoped_id]}]" == test }
              at.empty? ? rspec(["#{@file}#{test}", "--dry-run"]).map(&:first).uniq(&:id) : at
            else # a full description, which stays the same when lines move
              all_examples.select { |e| e.full_description == test }
            end
    lines = found.map { |e| e.metadata[:line_number] }.uniq
    if found.empty?
      why = test.match?(/\A\d+\z/) ? "no example on line #{test} (is it defined conditionally, or left out by a filter in .rspec or spec_helper?)" : "no example there"
      return [nil, nil, why]
    end
    if lines.size > 1
      return [nil, nil, "names #{found.size} examples; give the line of one: #{found.first(5).map(&:location).join(", ")}"]
    end

    name = found.first.full_description
    name += " and #{found.size - 1} more on line #{lines.first}" if found.size > 1
    [found.map(&:id), name, nil]
  end

  def run_once(keys, seed)
    argv = @scope == "file" ? [@file, "--seed", seed.to_s] : [*keys, "--order", "defined"]
    rspec(argv).each do |example, outcome|
      yield example.id, outcome, (failure_output(example) if outcome == :fail)
    end
  end

  # run_shuffled runs the specs in the directory it was started for, or just
  # the examples keys names, in the order `rspec DIR --seed SEED` runs them.
  # RSpec orders examples by a hash of their ids and the seed, so a subset
  # runs in the order it has within the whole.
  def run_shuffled(keys, seed)
    rspec([*(keys.empty? ? [@file] : keys), "--seed", seed.to_s]).each do |example, outcome|
      where = [example.metadata[:file_path].to_s.delete_prefix("./"), example.metadata[:line_number]]
      yield example.id, where, example.full_description, outcome, (failure_output(example) if outcome == :fail)
    end
  end

  private

  # all_examples are the file's examples, from one dry run made on first use.
  def all_examples
    @all_examples ||= rspec([@file, "--dry-run"]).map(&:first).uniq(&:id)
  end

  # rspec runs RSpec in this process with argv, as `rspec ARGV` would, and
  # returns the examples that finished with how. It exits if the files do not load.
  def rspec(argv)
    RSpec.clear_examples
    RSpec.configuration.instance_variable_set(:@preferred_options, @base_options.dup)
    err = StringIO.new
    runner = RSpec::Core::Runner.new(RSpec::Core::ConfigurationOptions.new(argv))
    runner.setup(err, NULL_OUT)
    if RSpec.world.wants_to_quit || (RSpec.world.respond_to?(:rspec_is_quitting) && RSpec.world.rspec_is_quitting)
      @events.error("loading #{argv.first}: #{err.string.strip}")
      exit 3
    end
    collector = FlakegateCollector.new
    RSpec.configuration.reporter.register_listener(collector, :example_passed, :example_failed, :example_pending)
    runner.run_specs(RSpec.world.ordered_example_groups)
    collector.finished
  end

  def failure_output(example)
    e = example.exception
    return ["failed with no exception"] unless e

    lines = e.message.to_s.lines.map(&:rstrip).reject(&:empty?)
    lines = [e.class.name] if lines.empty?
    where = Array(e.backtrace).find { |l| l.start_with?(@root, "./", "spec/") && !l.include?("/gems/") }
    lines[0] = "#{where.delete_prefix(@root).sub(/:in .*/, "")}: #{lines[0]}" if where
    lines
  end
end

# FlakegateRSpec starts the driver, by itself or from driver/preload.rb.
module FlakegateRSpec
  def self.boot
    %w[lib spec].each { |d| $LOAD_PATH.unshift(File.expand_path(d)) }
    require "rspec/core"
  end

  # preload boots and loads what .rspec requires (spec_helper) and
  # rails_helper, which spec files require and which loads the app, so a
  # process forked from this one starts with them loaded.
  def self.preload
    boot
    opts = RSpec::Core::ConfigurationOptions.new([]).options
    Array(opts[:libs]).each { |l| $LOAD_PATH.unshift(File.expand_path(l)) }
    Array(opts[:requires]).each { |r| require r }
    require "rails_helper" if File.exist?("spec/rails_helper.rb")
  end

  # start serves commands for file until stdin closes.
  def self.start(file, scope, events)
    Flakegate::Driver.serve(FlakegateRSpecAdapter.new(file, scope, events), events)
  end
end

unless defined?(Flakegate::Driver::PRELOAD)
  args = Flakegate::Driver.args
  FlakegateRSpec.boot
  FlakegateRSpec.start(args.fetch("file"), args.fetch("scope"), Flakegate::Driver::Events.new)
end
