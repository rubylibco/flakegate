# typed: true
# frozen_string_literal: true

require "json"

module Flakegate
  # Driver holds what the test drivers share: their arguments and the events
  # they write. It runs inside the project's test process, so it uses only
  # Ruby's standard library.
  #
  # Events are JSON lines, one per line in $FLAKEGATE_EVENTS:
  #
  #   {"event":"found","test":"12","name":"Order#total adds items"}
  #   {"event":"missing","test":"99","why":"no test there"}
  #   {"event":"pass","test":"12"}
  #   {"event":"fail","test":"12","seed":4242,"output":["spec/order_spec.rb:14: expected 3, got 2"]}
  #   {"event":"skip","test":"12"}
  #   {"event":"timing","seconds":1.25}
  #   {"event":"error","message":"loading spec/order_spec.rb: NameError: ..."}
  module Driver
    def self.args
      JSON.parse(ARGV.fetch(0))
    end

    # Events writes events to the file the runner reads.
    class Events
      def initialize(path = ENV.fetch("FLAKEGATE_EVENTS"))
        @io = File.open(path, "a")
        @io.sync = true
      end

      def emit(event)
        @io.puts(JSON.generate(event))
      end

      def error(message)
        emit("event" => "error", "message" => message)
        warn message
      end
    end
  end
end
