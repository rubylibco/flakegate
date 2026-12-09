# typed: true
# frozen_string_literal: true

module Flakegate
  module Driver
    # Chaos changes when threads run, to bring out the two commonest kinds of
    # flaky test: async wait and concurrency (Luo et al., FSE 2014). Plain
    # reruns rarely do: Ruby's GVL switches threads every 100ms or at I/O, so
    # a race in a few lines of Ruby almost never shows, and a worker that is
    # nearly always fast enough always is on an idle machine. While on, it
    #
    # - switches threads (Thread.pass) at random lines of the project's code,
    #   so an unsynchronized read-modify-write interleaves;
    # - delays the start of new threads by up to MAX_START_DELAY, as FlakeRake
    #   inserts sleeps (Rahman et al., 2024), so code that waits a fixed time
    #   for a thread's work sees it late;
    # - stretches each sleep by up to MAX_STRETCH times, so code that sleeps
    #   to let something finish, or sleeps close to a deadline, sees time as
    #   a slow machine would.
    #
    # A test that waits properly (join, Queue, ConditionVariable, Mutex)
    # passes under all of these.
    module Chaos
      SWITCH_CHANCE = 0.1 # of a thread switch at each line of project code
      MAX_START_DELAY = 0.02 # seconds
      MAX_STRETCH = 2.0

      class << self
        def on?
          @on == true
        end

        # enable turns chaos on, with choices drawn from seed.
        def enable(seed)
          @rng = Random.new(seed)
          @paths ||= {}
          @root ||= "#{Dir.pwd}/"
          @tp ||= TracePoint.new(:line) do |t|
            Thread.pass if project?(t.path) && @rng.rand < SWITCH_CHANCE
          end
          @on = true
          @tp.enable
        end

        def disable
          @on = false
          @tp.disable if @tp
        end

        # start_delay waits before a new thread's block, sometimes.
        def start_delay
          Kernel.sleep(@rng.rand * MAX_START_DELAY) if on? && @rng.rand < 0.5
        end

        # stretch is how long a sleep of seconds lasts under chaos.
        def stretch(seconds)
          return seconds unless on? && seconds.is_a?(Numeric) && seconds.positive?

          seconds * (1 + (@rng.rand * (MAX_STRETCH - 1)))
        end

        private

        def project?(path)
          @paths.fetch(path) do
            rel = path.start_with?(@root) ? path[@root.size..-1] : nil
            @paths[path] = !rel.nil? && !rel.start_with?("vendor/") && !rel.include?("/gems/") && !rel.include?("flakegate/driver/")
          end
        end
      end

      # Sleep stretches sleeps under chaos. It is defined on Object, ahead of
      # Kernel#sleep, as prepending to Kernel does not reach classes that
      # included it before Ruby 3.0.
      module Sleep
        private

        def sleep(seconds = nil)
          return Kernel.method(:sleep).call if seconds.nil? # forever, until woken

          Kernel.sleep(Chaos.stretch(seconds))
        end
      end
      Object.include(Sleep)
    end
  end
end
