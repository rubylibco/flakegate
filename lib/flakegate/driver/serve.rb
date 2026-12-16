# typed: true
# frozen_string_literal: true

require "json"
require_relative "state"
require_relative "trace"
require_relative "chaos"
require_relative "unordered"
require_relative "network"
require_relative "clock"

module Flakegate
  # Driver holds what the test drivers share. A driver runs inside the
  # project's test process: it loads one test file once, then serves commands
  # from flakegate until its stdin closes, so later rounds of runs pay nothing
  # to start Ruby or load the app. It uses only Ruby's standard library and
  # the test framework, and keeps to what Ruby 2.6 has, since it runs on the
  # project's Ruby with the project's bundle.
  #
  # Commands are JSON lines on stdin:
  #
  #   {"op":"list","tests":["12"]}                        find the tests
  #   {"op":"run","tests":["12"],"count":20,"seed":4242}  run them count times
  #   {"op":"run",...,"leaks":true}                       and report threads they leave running
  #   {"op":"run",...,"state":true}                       and report shared state their first run in this process leaves changed
  #   {"op":"run",...,"chaos":true}                       with threads switched and delayed at random (see chaos.rb)
  #   {"op":"run",...,"unordered":true}                   with unordered results shuffled (see unordered.rb)
  #   {"op":"run",...,"travel":[1798761570.0, ...]}       with the clock at each moment in turn, one per run (see clock.rb)
  #   {"op":"run",...,"same_seed":true}                   every run with seed itself, to see if the seed decides the outcome
  #   {"op":"run",...,"network":true}                     and report the hosts beyond this machine they connect to
  #   {"op":"run",...,"trace":true}                       and report the project's lines some runs execute and others do not
  #   {"op":"run",...,"tz":"Etc/GMT-14"}                  with the local time zone set to that
  #   {"op":"shuffle","tests":[],"seed":4242}             run every test (or those keys) once, in a random order
  #
  # Events are JSON lines in $FLAKEGATE_EVENTS, and every command ends with done:
  #
  #   {"event":"found","test":"12","name":"Order#total adds items"}
  #   {"event":"missing","test":"99","why":"no test there"}
  #   {"event":"pass","test":"12"}
  #   {"event":"fail","test":"12","seed":4242,"output":["spec/order_spec.rb:14: expected 3, got 2"]}
  #   {"event":"skip","test":"12"}
  #   {"event":"timing","seconds":1.25}
  #   {"event":"leaks","count":2,"runs":4,"stack":["thread ... is sleeping", ...],"files":4,"file":"tmp/report.csv"}
  #   {"event":"state","changes":["ENV[\"API_URL\"] was set", "Cart.@@tax changed from 0.2 to 0.25"]}
  #   {"event":"network","hosts":["api.example.com:443"]}
  #   {"event":"lines","fails":3,"passes":27,"lines":[["app/models/cart.rb",42,3,0], ...]}  (path, line, failing and passing runs that ran it)
  #   {"event":"pass","test":"./spec/a_spec.rb[1:2]","file":"spec/a_spec.rb","line":7,"name":"A works"}  (shuffle, in run order)
  #   {"event":"done"}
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

    # serve runs commands with adapter until stdin closes. The adapter knows
    # the test framework:
    #
    #   resolve(test) -> [keys, name, why]: the tests test names, by the
    #     framework's own keys, and its name; or nil keys and why not.
    #   run_once(keys, seed) { |key, outcome, output| }: runs the tests once,
    #     with the rest of the file if it was started for that, and yields how
    #     each test that ran ended: :pass, :fail or :skip.
    #   run_shuffled(keys, seed) { |key, [file, line], name, outcome, output| }:
    #     for the "order" scope, runs the tests in its directory (or just
    #     keys) once, in the random order seed picks, as the framework's own
    #     command with that seed would, and yields each as it ends.
    def self.serve(adapter, events)
      commands = $stdin.dup
      $stdin.reopen(File::NULL) # the tests themselves get no input
      resolved = {}
      found = {} # test => what resolve returned
      commands.each_line do |line|
        cmd = JSON.parse(line)
        if cmd["op"] == "shuffle"
          shuffle(adapter, events, cmd)
          events.emit("event" => "done")
          next
        end
        tests = cmd.fetch("tests")
        tests.each do |test|
          # Resolved once, but reported on every command: a later list must find it too.
          found[test] ||= adapter.resolve(test)
          keys, name, why = found[test]
          resolved[test] = keys
          if keys
            events.emit("event" => "found", "test" => test, "name" => name)
          else
            events.emit("event" => "missing", "test" => test, "why" => why)
          end
        end
        run(adapter, events, tests, resolved, cmd) if cmd["op"] == "run"
        events.emit("event" => "done")
      end
      adapter.finish if adapter.respond_to?(:finish)
    end

    # shuffle runs the tests once in a random order: see run_shuffled above.
    def self.shuffle(adapter, events, cmd)
      seed = cmd.fetch("seed").to_i
      srand seed
      adapter.run_shuffled(cmd.fetch("tests"), seed) do |key, (file, line), name, outcome, output|
        ev = { "event" => outcome.to_s, "test" => key, "file" => file, "line" => line, "name" => name }
        ev["output"] = output if outcome == :fail
        events.emit(ev)
      end
    end

    def self.run(adapter, events, tests, resolved, cmd)
      wanted = {} # key => tests as given
      tests.each { |t| (resolved[t] || []).each { |k| (wanted[k] ||= []) << t } }
      return if wanted.empty?

      # A library starts some threads on first use and keeps them (a pool, a
      # reaper): those are running after the tests' first run in this process,
      # so threads are counted from then, and a leak is one a later run adds.
      tz_was = ENV["TZ"]
      ENV["TZ"] = cmd["tz"] if cmd["tz"] # Ruby resets its time zone when TZ changes
      before = [] # threads running when counting starts
      before_io = nil # likewise, open files and sockets
      if cmd["leaks"] && @ran[wanted.keys.sort]
        before.concat(Thread.list)
        before_io = open_ios
      end
      # State is compared around the tests' first run in this process: a test
      # that sets state and never restores it sets it the same way every run,
      # so later runs would show no change.
      check_state = cmd["state"] && !@ran[wanted.keys.sort]
      state_seconds = 0.0 # time spent taking snapshots, left out of the timing
      tracer = cmd["trace"] ? LineTrace.new : nil
      leak_runs = 0
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      seed = cmd.fetch("seed").to_i
      Chaos.enable(seed) if cmd["chaos"]
      Network.start if cmd["network"]
      Unordered.enable(seed) if cmd["unordered"]
      cmd.fetch("count").times do |i|
        run_seed = cmd["same_seed"] ? seed : (seed + i) % 0xFFFF
        srand run_seed
        travel = cmd["travel"]
        Clock.move(travel[i % travel.size].to_f) if travel && !travel.empty?
        state_before = nil
        if check_state && i.zero?
          t = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          modules = State.app_modules
          state_before = State.snapshot(modules)
          state_seconds += Process.clock_gettime(Process::CLOCK_MONOTONIC) - t
        end
        outcomes = []
        tracer.start if tracer
        adapter.run_once(wanted.keys, run_seed) do |key, outcome, output|
          outcomes << outcome if wanted.key?(key)
          (wanted[key] || []).each do |test|
            ev = { "event" => outcome.to_s, "test" => test }
            ev.merge!("seed" => run_seed, "output" => output) if outcome == :fail
            events.emit(ev)
          end
        end
        if tracer
          tracer.stop(outcomes.include?(:fail) ? :fail : outcomes.include?(:pass) ? :pass : :skip) # rubocop:disable Style/NestedTernaryOperator
        end
        if state_before
          t = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          events.emit("event" => "state", "changes" => State.diff(state_before, State.snapshot(modules)))
          state_seconds += Process.clock_gettime(Process::CLOCK_MONOTONIC) - t
        end
        if !before.empty?
          leak_runs += 1
        elsif cmd["leaks"]
          before.concat(Thread.list)
          before_io = open_ios
        end
        @ran[wanted.keys.sort] = true
      end
      Chaos.disable if cmd["chaos"]
      Clock.disable if cmd["travel"]
      events.emit("event" => "network", "hosts" => Network.stop) if cmd["network"]
      Unordered.disable if cmd["unordered"]
      ENV["TZ"] = tz_was if cmd["tz"]
      # The time the runs took, without loading: the runner budgets by it.
      events.emit("event" => "timing", "seconds" => [Process.clock_gettime(Process::CLOCK_MONOTONIC) - started - state_seconds, 0.0].max)
      report_leaks(events, before, before_io || {}, leak_runs) if leak_runs.positive?
      events.emit(tracer.event) if tracer
    end
    @ran = {} # tests (by keys) run in this process: threads they start first time may be a library's

    # IGNORED_THREADS are the name prefixes of threads Ruby and common gems
    # start once, on first use, and keep: started by a test, they are not its
    # leak. Most are also left out by counting threads from a test's second
    # run, but a test run once in its process has no second run.
    IGNORED_THREADS = [
      "Timeout stdlib thread", "connection_pool.reaper",
      "io-worker-", "fast-worker-", # concurrent-ruby's global executors
      "AR Pool Reaper", # ActiveRecord's connection pool reaper
    ].freeze

    # open_ios are the files and sockets open now, by object id, after a
    # garbage collection closes those nothing holds any more.
    def self.open_ios
      GC.start
      ObjectSpace.each_object(IO).reject { |io| io.closed? rescue true }.to_h { |io| [io.object_id, io] } # rubocop:disable Style/RescueModifier
    end

    # report_leaks reports the threads started since before that are still
    # running, after giving those that are finishing about a second, and the
    # files and sockets opened since before_io that are still open. runs is
    # how many runs could have left them.
    def self.report_leaks(events, before, before_io, runs)
      running = lambda do
        (Thread.list - before).select { |t| t.alive? && !t.name.to_s.start_with?(*IGNORED_THREADS) }
      end
      leaked = running.call
      wait = 0.001
      until leaked.empty? || wait > 0.512
        sleep wait
        wait *= 2
        leaked = running.call
      end
      ios = open_ios.reject { |id, _| before_io.key?(id) }.values
      first_io = ios.first
      events.emit("event" => "leaks", "count" => leaked.size, "runs" => runs, "stack" => leaked.first ? thread_stack(leaked.first) : [],
                  "files" => ios.size, "file" => first_io ? io_name(first_io) : nil)
    end

    # io_name says what an IO is: a file's path relative to the project, or its class.
    def self.io_name(io)
      path = io.respond_to?(:path) ? (io.path rescue nil) : nil # rubocop:disable Style/RescueModifier
      return io.class.name.to_s unless path.is_a?(String)

      path.delete_prefix("#{Dir.pwd}/")
    end

    # thread_stack describes a thread: where it is now and where it was started.
    def self.thread_stack(thread)
      root = "#{Dir.pwd}/"
      short = lambda { |l| "    #{l.to_s.delete_prefix(root)}" }
      status = { "sleep" => "waiting", "run" => "running" }.fetch(thread.status.to_s, thread.status.to_s)
      lines = ["thread #{thread.name ? "#{thread.name.inspect} " : ""}is #{status}, at:"]
      lines.concat(Array(thread.backtrace).first(5).map(&short))
      origin = THREAD_ORIGINS[thread]
      if origin
        lines << "started by:"
        lines.concat(origin.first(5).map(&short))
      end
      lines
    end

    # THREAD_ORIGINS holds where each thread was started. Not an
    # ObjectSpace::WeakMap: it holds its values weakly too, so a garbage
    # collection could drop a running thread's origin. Ended threads are
    # pruned as new ones start.
    THREAD_ORIGINS = {}.compare_by_identity
    THREAD_ORIGINS_LOCK = Mutex.new

    # ThreadOrigin notes where each thread is started, so a leaked thread can
    # be traced to the test that started it.
    ThreadOrigin = Module.new do
      define_method(:initialize) do |*args, &block|
        if Chaos.on? && block
          inner = block
          block = proc do |*a|
            Chaos.start_delay
            inner.call(*a)
          end
        end
        super(*args, &block)
        # Without Thread.new itself, flakegate's own frames and the gems', which leaves the test's.
        origin = Array(Kernel.caller(2)).reject do |l|
          l.include?("/flakegate/driver/") || l.include?("/gems/") || l.include?("/lib/ruby/") || l.start_with?("<internal:")
        end
        THREAD_ORIGINS_LOCK.synchronize do
          THREAD_ORIGINS.delete_if { |t, _| !t.alive? } if THREAD_ORIGINS.size > 256
          THREAD_ORIGINS[self] = origin
        end
      end
    end
    Thread.prepend(ThreadOrigin)
  end
end
