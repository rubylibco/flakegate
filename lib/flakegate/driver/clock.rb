# typed: true
# frozen_string_literal: true

require "date"

module Flakegate
  module Driver
    # Clock moves the time Ruby reports (Time.now, Date.today, DateTime.now,
    # and with them ActiveSupport's Time.current and Date.current) to a given
    # moment, from where it runs on as usual. Tests that compute "tomorrow",
    # "next month" or "a minute from now" pass most of the time and fail at
    # the end of a day, a month or a year; moved there, they fail now. Code
    # that reads the system clock directly (Process.clock_gettime) is not moved.
    module Clock
      class << self
        def on?
          @on == true
        end

        # move sets the clock to at (seconds since the epoch) from now on.
        def move(at)
          install
          @offset = at - Process.clock_gettime(Process::CLOCK_REALTIME)
          @on = true
        end

        def disable
          @on = false
        end

        def offset
          on? ? @offset : 0
        end

        private

        def install
          return if @installed

          Time.singleton_class.prepend(TimeNow)
          Date.singleton_class.prepend(DateToday)
          DateTime.singleton_class.prepend(DateTimeNow)
          @installed = true
        end
      end

      # TimeNow moves Time.now.
      module TimeNow
        def now(*args)
          t = super
          Clock.on? ? t + Clock.offset : t
        end
        ruby2_keywords(:now) if respond_to?(:ruby2_keywords, true)
      end

      # DateToday moves Date.today, which reads the system clock itself.
      module DateToday
        def today(*args)
          Clock.on? ? Time.now.to_date : super
        end
      end

      # DateTimeNow moves DateTime.now likewise.
      module DateTimeNow
        def now(*args)
          Clock.on? ? Time.now.to_datetime : super
        end
      end
    end
  end
end
