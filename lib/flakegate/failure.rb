# typed: strict
# frozen_string_literal: true

module Flakegate
  module Runner
    # MAX_FAILURE_LINES caps how much of a failed run's output is kept for the report.
    MAX_FAILURE_LINES = 12

    # ERROR_LINE matches output that reports a failure rather than logs
    # progress: a line from a test file (the drivers start a failure with
    # one), RSpec's "Failure/Error:", an exception's class (an Error, or any
    # namespaced class before its message), or an expectation's
    # expected and actual values.
    ERROR_LINE = T.let(
      %r{_(spec|test)\.rb:\d+|^\s*Failure/Error:|\b[A-Z]\w*(Error|Exception)\b|\b[A-Z]\w*(::[A-Z]\w*)+: |^\s*(expected|got|Expected|Actual):?\s},
      Regexp
    )
    # LOG_LINE matches log output at a level below warning, such as Rails'
    # "DEBUG -- : SELECT ..." when a logger writes into the message.
    LOG_LINE = T.let(/\b(INFO|DEBUG|TRACE)\b|\blevel=(info|debug)\b/, Regexp)

    class << self
      extend T::Sig

      # failure_lines picks up to max lines of a failed run's output that show
      # why it failed: from the first line that reports an error, with the
      # lines after it for context, such as the expected and actual values.
      # Logging before the error, which can be hundreds of lines, is left out.
      # With no such line it keeps the last lines, which are closer to the
      # failure than the first.
      sig { params(lines: T::Array[String], max: Integer).returns(T::Array[String]) }
      def failure_lines(lines, max)
        i = lines.index { |l| error_line?(l) }
        return T.must(lines[i, max]) if i

        lines.last(max)
      end

      sig { params(line: String).returns(T::Boolean) }
      def error_line?(line) = ERROR_LINE.match?(line) && !LOG_LINE.match?(line)
    end
  end
end
