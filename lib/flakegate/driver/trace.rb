# typed: true
# frozen_string_literal: true

module Flakegate
  module Driver
    # LineTrace records which of the project's lines each run executes, and
    # counts, for each line, the failing and passing runs that executed it. A
    # line that runs only when the test fails, or only when it passes, points
    # at where the flaky behavior is (as RootFinder does: Lam et al., "Root
    # Causing Flaky Tests in a Large-Scale Industrial Setting", ISSTA 2019).
    # Coverage cannot do it: it counts only files loaded after it starts, and
    # the tests are loaded before any run.
    class LineTrace
      def initialize
        @root = "#{Dir.pwd}/"
        @app = {} # path => path relative to the project, or false if not the project's
        @hits = {} # [path, line] => [failing runs, passing runs]
        @fails = 0
        @passes = 0
        @run = {}
        @tp = TracePoint.new(:line) do |t|
          rel = @app.fetch(t.path) { @app[t.path] = app_path(t.path) }
          @run[[rel, t.lineno]] = true if rel
        end
      end

      # start traces the next run.
      def start
        @run = {}
        @tp.enable
      end

      # stop ends the run, which ended with outcome: :fail, :pass or :skip.
      def stop(outcome)
        @tp.disable
        return if outcome == :skip

        i = outcome == :fail ? 0 : 1
        outcome == :fail ? @fails += 1 : @passes += 1
        @run.each_key { |k| (@hits[k] ||= [0, 0])[i] += 1 }
      end

      # event reports the lines some runs executed and others did not: lines
      # every run executed tell nothing.
      def event
        total = @fails + @passes
        lines = @hits.select { |_, (f, p)| f + p < total }.map { |(path, line), (f, p)| [path, line, f, p] }
        { "event" => "lines", "fails" => @fails, "passes" => @passes, "lines" => lines }
      end

      private

      def app_path(path)
        return false unless path.start_with?(@root)

        rel = path[@root.size..-1]
        return false if rel.start_with?("vendor/") || rel.include?("/gems/") || rel.include?("flakegate/driver/")

        rel
      end
    end
  end
end
