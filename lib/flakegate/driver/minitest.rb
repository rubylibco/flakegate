# typed: true
# frozen_string_literal: true

# The Minitest driver: see serve.rb. It is started as
#
#   ruby minitest.rb '{"file":"test/order_test.rb","scope":"alone"}'
#
# Tests are named by the line of their `def test_...` or `test "..." do`, by
# method name ("test_total"), or by class and name ("OrderTest#test_total"). A
# line names every test defined on it, as define_method in a loop defines them.

require_relative "serve"

# MinitestAdapter loads one test file and runs its tests for Flakegate::Driver.serve.
class FlakegateMinitestAdapter
  def initialize(file, scope)
    @file = File.expand_path(file)
    @scope = scope
    # The tests defined in the file, in order: [class, method name, line].
    @defined = Minitest::Runnable.runnables.flat_map do |klass|
      next [] unless klass.respond_to?(:methods_matching)

      klass.methods_matching(/\Atest_/).map do |m|
        path, line = klass.instance_method(m).source_location
        [klass, m, line] if path && File.expand_path(path) == @file
      end.compact
    end
    @defined.sort_by! { |klass, m, line| [line, klass.name.to_s, m] }
    @by_key = {}
    @defined.each { |klass, m, _| @by_key["#{klass.name}##{m}"] = [klass, m] }
  end

  def resolve(test)
    matches =
      if test.match?(/\A\d+\z/)
        line = test.to_i
        # The tests defined on the line, else the last one before it.
        exact = @defined.select { |_, _, l| l == line }
        exact.empty? ? @defined.select { |_, _, l| l <= line }.last(1) : exact
      elsif test.include?("#")
        @defined.select { |k, m, _| "#{k.name}##{m}" == test }
      else
        name = test.start_with?("test_") ? test : "test_#{test.gsub(/\s+/, "_")}"
        @defined.select { |_, m, _| m == name }
      end
    return [nil, nil, "no test there"] if matches.empty?
    if matches.size > 1 && matches.map { |_, _, l| l }.uniq.size > 1
      return [nil, nil, "names #{matches.size} tests: #{matches.map { |k, m, _| "#{k.name}##{m}" }.join(", ")}"]
    end

    klass, m, line = matches.first
    name = "#{klass.name}##{m}"
    name += " and #{matches.size - 1} more defined on line #{line}" if matches.size > 1
    [matches.map { |k, mm, _| "#{k.name}##{mm}" }, name, nil]
  end

  def run_once(keys, seed)
    Minitest.seed = seed if Minitest.respond_to?(:seed=) # older Minitest has no seed to set
    if @scope == "file"
      # The order `ruby FILE --seed SEED` runs the file's tests in, as Minitest.run_all_suites picks it.
      suites = Minitest::Runnable.runnables.shuffle
      parallel, serial = suites.partition { |s| s.respond_to?(:run_order) && s.run_order == :parallel }
      (serial + parallel).each do |klass|
        next unless klass.respond_to?(:runnable_methods)

        klass.runnable_methods.each do |m|
          path, = klass.instance_method(m).source_location
          next unless path && File.expand_path(path) == @file

          yield "#{klass.name}##{m}", *outcome(klass.new(m).run)
        end
      end
    else
      keys.each do |key|
        klass, m = @by_key.fetch(key)
        yield key, *outcome(klass.new(m).run)
      end
    end
  end

  private

  def outcome(result)
    return [:skip, nil] if result.skipped?
    return [:pass, nil] if result.passed?

    output = result.failures.flat_map do |f|
      lines = f.message.to_s.lines.map(&:rstrip).reject(&:empty?)
      lines[0] = "#{f.location.sub(%r{\A#{Regexp.escape(Dir.pwd)}/}, "")}: #{lines[0]}" if lines.any? && f.respond_to?(:location)
      lines
    end
    [:fail, output]
  end
end

# FlakegateMinitest starts the driver, by itself or from driver/preload.rb.
module FlakegateMinitest
  # boot loads Minitest, without running every test at exit as minitest/autorun would.
  def self.boot
    %w[lib test].each { |d| $LOAD_PATH.unshift(File.expand_path(d)) }
    require "minitest"
    Minitest.class_variable_set(:@@installed_at_exit, true)
  end

  # preload boots and loads the project's test helper, which test files
  # require and which usually loads the app, so a process forked from this
  # one starts with them loaded.
  def self.preload
    boot
    require "test_helper" if File.exist?("test/test_helper.rb")
  end

  # start loads file and serves commands for it until stdin closes.
  def self.start(file, scope, events)
    begin
      load File.expand_path(file)
    rescue Exception => e # rubocop:disable Lint/RescueException
      events.error("loading #{file}: #{e.class}: #{e.message}\n#{Array(e.backtrace).first(5).join("\n")}")
      exit 3
    end
    Flakegate::Driver.serve(FlakegateMinitestAdapter.new(file, scope), events)
  end
end

unless defined?(Flakegate::Driver::PRELOAD)
  args = Flakegate::Driver.args
  FlakegateMinitest.boot
  FlakegateMinitest.start(args.fetch("file"), args.fetch("scope"), Flakegate::Driver::Events.new)
end
