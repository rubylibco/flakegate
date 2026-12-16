# typed: strict
# frozen_string_literal: true

require "json"
require "rbconfig"
require "tempfile"

module Flakegate
  # Runner reruns Ruby tests many times and counts how often each one fails.
  #
  # Ruby test frameworks have nothing like `go test -count`, and starting a
  # process per run would spend the budget booting the app. So each call starts
  # one process running a small driver (lib/flakegate/driver), which loads the
  # test file once and reruns the tests inside it, writing one JSON event per
  # run, like `go test -json`.
  module Runner
    extend T::Sig

    # Scope is what else runs alongside a test.
    class Scope < T::Enum
      enums do
        # Only this test. Shows flakiness that comes from the test itself.
        Alone = new("alone")
        # The whole file in a random order, counting only this test. Shows
        # flakiness from state another test leaves behind (test order dependence).
        WithFile = new("file")
      end
    end

    # Condition is a setting tests are run under to expose different kinds of flakiness.
    class Condition < T::Struct
      extend T::Sig

      const :scope, Scope, default: Scope::Alone
      # Keep every CPU busy while the test runs, so timing bugs show up (as in Shaker, ICSME 2020).
      const :stress, T::Boolean, default: false
      # Set the local time zone to one whose date differs from UTC's (see
      # Runner.other_date_zone), so a test that mixes the local date with UTC
      # or the app's zone fails now, not only at some hours of the day. A
      # Ruby-only condition: Go's flakegate has no counterpart.
      const :tz, T::Boolean, default: false
      # Switch threads at random lines, delay thread starts and stretch sleeps
      # (see driver/chaos.rb), so races and fixed waits fail now. Ruby only.
      const :chaos, T::Boolean, default: false
      # Shuffle results whose order nothing promises (SQL with no ORDER BY,
      # Dir.children; see driver/unordered.rb). Ruby only.
      const :unordered, T::Boolean, default: false
      # Run two copies of the test at once, as parallel CI processes do, so
      # a fixed port, file path or other resource they share collides. Ruby only.
      const :pair, T::Boolean, default: false
      # Move the clock to the end of a day, a month and a year, one per run
      # (Runner.travel_moments, driver/clock.rb), so a date bug that shows at
      # some moments fails now. Ruby only.
      const :travel, T::Boolean, default: false
      # Run the test as the first and only test in a brand-new process, with
      # nothing preloaded and nothing checked around it, as
      # `bundle exec rspec FILE:LINE` does: once per process, so every run is
      # the first. Warm processes hide a test that fails only when nothing
      # ran before it (a connection, cache or class set up lazily on first
      # use); CI's random order and sharding put it first now and then. Ruby only.
      const :cold, T::Boolean, default: false

      sig { returns(String) }
      def to_s
        [scope.serialize, ("stress" if stress), ("tz" if tz), ("chaos" if chaos), ("unordered" if unordered), ("pair" if pair),
         ("travel" if travel), ("cold" if cold)].compact.join(",")
      end

      # probe is whether the condition shows a fault in a few runs if it shows
      # it at all: what it changes is the same every run (the date, an order
      # that does not hold), unlike timing. It gets at most PROBE_RUNS runs.
      sig { returns(T::Boolean) }
      def probe = tz || unordered || travel

      sig { params(other: T.untyped).returns(T::Boolean) }
      def ==(other)
        return false unless other.is_a?(Condition)

        other.scope == scope && other.stress == stress && other.tz == tz && other.chaos == chaos && other.unordered == unordered &&
          other.pair == pair && other.travel == travel && other.cold == cold
      end
      alias eql? ==

      sig { returns(Integer) }
      def hash = [scope, stress, tz, chaos, unordered, pair, travel, cold].hash

      # parse reads a condition as to_s writes it, e.g. "alone", "file,stress", "alone,tz" or "alone,chaos".
      sig { params(text: String).returns(Condition) }
      def self.parse(text)
        name, *rest = text.split(/[,+]/).map(&:strip)
        scope = Scope.try_deserialize(name)
        if scope.nil? || (rest - %w[stress tz chaos unordered pair travel cold]).any?
          raise ArgumentError, "unknown condition #{text.inspect}; want alone or file, optionally with ,stress, ,tz, ,chaos, ,unordered, ,pair, ,travel or ,cold"
        end
        raise ArgumentError, "condition #{text.inspect}: cold runs the test alone" if rest.include?("cold") && scope != Scope::Alone

        new(scope: scope, stress: rest.include?("stress"), tz: rest.include?("tz"), chaos: rest.include?("chaos"),
            unordered: rest.include?("unordered"), pair: rest.include?("pair"), travel: rest.include?("travel"), cold: rest.include?("cold"))
      end
    end

    # Tally counts the runs of a test under one condition.
    class Tally < T::Struct
      const :condition, Condition
      prop :passes, Integer, default: 0
      prop :fails, Integer, default: 0
    end

    # Result is the outcome of all runs of one test.
    class Result < T::Struct
      extend T::Sig

      const :file, String # test file, relative to the project, e.g. "spec/orders_spec.rb"
      const :test, String # the test as given: a line, a name or an RSpec id, e.g. "12"
      prop :name, String, default: "" # what the test framework calls it, e.g. "Order#total adds items"
      prop :passes, Integer, default: 0
      prop :fails, Integer, default: 0
      prop :skips, Integer, default: 0 # runs where the test skipped itself; not counted in runs
      prop :tallies, T::Array[Tally], default: [] # runs per condition, in the order first run
      prop :first_failure, T.nilable(T::Array[String]) # the failure message from its first failed run
      prop :repro, String, default: "" # a command that replays the first failed run
      prop :cold_repro, String, default: "" # the framework's own command, from a failed cold run; see Condition#cold
      prop :err, String, default: "" # why flakegate could not finish checking this test; empty if it did
      # seconds the runs took inside the test process, without loading it; for
      # a test run with its file, this includes the rest of the file's tests.
      prop :seconds, Float, default: 0.0

      # Threads the test left running after it ended, from the call that left
      # the most. Zero when it left none or was not checked.
      prop :leaked, Integer, default: 0
      prop :leak_runs, Integer, default: 0 # runs that could leak in that call (not the first in its process): leaked close to it means every run leaks
      prop :leak, T::Array[String], default: [] # where the first thread left running in that call is, and who started it
      # Files and sockets the test left open, from the call that left the
      # most; reported when about one or more per run, and the first one's path.
      prop :files_left, Integer, default: 0
      prop :files_runs, Integer, default: 0
      prop :file_left, String, default: ""
      # Shared state its first run in a process left changed, e.g. "ENV[\"API_URL\"] was set".
      # Empty when it left none or was not checked.
      prop :state_left, T::Array[String], default: []
      # Where the failing runs went differently from the passing ones, from
      # rerunning a flaky test with line tracing; see Runner.suspects.
      prop :suspects, T::Array[String], default: []
      # Hosts beyond this machine and its private network it connected to,
      # as "host:port". Empty when it connected to none or was not checked.
      prop :network, T::Array[String], default: []
      # The seed of the first failed run under each condition, by Condition#to_s.
      prop :fail_seeds, T::Hash[String, Integer], default: {}
      # A failed run's seed replayed: [seed, failed runs, runs], or nil if not replayed.
      prop :seed_replay, T.nilable([Integer, Integer, Integer])
      # Wall-clock seconds flakegate spent on the test: its runs, starting and
      # loading its processes, and the checks around them.
      prop :wall, Float, default: 0.0
      # Conditions it was not run under, or stopped early under, and why,
      # e.g. "file: one run took longer than its share of the budget (12.0s)".
      prop :notes, T::Array[String], default: []

      # display_name is the test's name, or its location until the framework named it.
      sig { returns(String) }
      def display_name = name.empty? ? test : name

      # location is the file and test, e.g. "spec/orders_spec.rb:12".
      sig { returns(String) }
      def location = Runner.location(file, test)

      # runs is the number of runs that finished.
      sig { returns(Integer) }
      def runs = passes + fails

      # status is "stable" (never failed), "flaky" (failed sometimes), "failing"
      # (failed every run), "skipped" (skipped itself every run, so it was not
      # checked), "not run" (the budget ran out before its turn) or "error"
      # (flakegate could not finish running it; see err).
      sig { returns(String) }
      def status
        if !err.empty? then "error"
        elsif runs.zero? && skips.positive? then "skipped"
        elsif runs.zero? then "not run"
        elsif fails.zero? then "stable"
        elsif passes.zero? then "failing"
        else "flaky"
        end
      end

      # fail_rate is the share of runs that failed.
      sig { returns(Float) }
      def fail_rate
        return 0.0 if runs.zero?

        fails.to_f / runs
      end

      # max_fail_rate is, for a test that never failed, the highest failure rate
      # still consistent with that at 95% confidence: the p where (1-p)^runs = 0.05.
      # About 3/runs; 0 failures in 200 runs gives 1.5%.
      sig { returns(Float) }
      def max_fail_rate
        return 1.0 if runs.zero?

        1 - (0.05**(1.0 / runs))
      end

      # add merges the runs in other into this result, keeping its first failure if it has one.
      sig { params(other: Result).void }
      def add(other)
        self.passes += other.passes
        self.fails += other.fails
        self.skips += other.skips
        self.seconds += other.seconds
        self.name = other.name if name.empty?
        if other.leaked > leaked
          self.leaked = other.leaked
          self.leak_runs = other.leak_runs
          self.leak = other.leak
        end
        self.state_left = other.state_left if state_left.empty?
        if other.files_left > files_left
          self.files_left = other.files_left
          self.files_runs = other.files_runs
          self.file_left = other.file_left
        end
        self.suspects = other.suspects if suspects.empty?
        self.network = (network + other.network).uniq
        self.fail_seeds = other.fail_seeds.merge(fail_seeds)
        self.seed_replay ||= other.seed_replay
        self.wall += other.wall
        self.notes = (notes + other.notes).uniq
        if first_failure.nil? && !other.first_failure.nil?
          self.first_failure = other.first_failure
          self.repro = other.repro
        end
        self.cold_repro = other.cold_repro if cold_repro.empty?
        other.tallies.each do |t|
          mine = tallies.find { |m| m.condition == t.condition }
          if mine
            mine.passes += t.passes
            mine.fails += t.fails
          else
            tallies << Tally.new(condition: t.condition, passes: t.passes, fails: t.fails)
          end
        end
      end
    end

    # Options says which tests in one file to rerun, and how many times.
    class Options < T::Struct
      const :file, String # test file relative to dir, e.g. "spec/orders_spec.rb"
      const :tests, T::Array[String] # tests in the file: lines, names or RSpec ids
      const :count, Integer # runs per test
      const :dir, String, default: "." # the project's root
      const :timeout, T.nilable(Float) # seconds for the whole call; nil means no limit
      const :condition, Condition, default: Condition.new
      const :ruby, T.nilable(T::Array[String]) # command that runs Ruby in the project; nil picks one
      const :cancel, T.nilable(Cancel)
      const :workers, T.nilable(Workers) # keep the test process for later calls; nil means one process per call
      const :leaks, T::Boolean, default: false # report threads the test leaves running; checked for one test run alone, from its second run
      const :state, T::Boolean, default: false # report shared state the test leaves changed; checked for one test run alone, on its first run in its process
      const :trace, T::Boolean, default: false # trace the project's lines each run executes, to set Result#suspects
      const :network, T::Boolean, default: false # note the hosts beyond this machine the test connects to; checked for one test run alone
      const :seed, T.nilable(Integer) # the first run's seed; nil picks one
      const :same_seed, T::Boolean, default: false # run every time with seed itself
    end

    # Error is a failure to run tests, as opposed to tests that failed.
    class Error < StandardError; end
    # TimedOut is a call that ran out of time before any test finished a run.
    class TimedOut < Error; end

    # Unavailable is raised when a condition cannot run in this project, e.g.
    # pair without a second test database: its runs would show only that.
    class Unavailable < Error; end

    # NO_DATABASE matches the errors of a test database that is not there or
    # has no schema, for a second copy that has its own (see Workers.copy_env).
    NO_DATABASE = T.let(Regexp.union(
                          /NoDatabaseError/, /database "[^"]*" does not exist/, /Unknown database/i,
                          /no such table/i, /relation "[^"]*" does not exist/, /PendingMigrationError/, /Migrations are pending/
                        ), Regexp)

    # Target is one test in one file.
    class Target < T::Struct
      extend T::Sig

      const :file, String # test file relative to dir
      const :test, String # a line, a name or an RSpec id
      const :dir, String, default: "." # the project's root
      const :weight, Float, default: 1.0 # its share of the budget relative to other targets; see Changes::Test#weight
    end

    # Budget says how to spend time across targets.
    class Budget < T::Struct
      const :total, Float # seconds
      const :max_runs, Integer # most runs per test
      const :conditions, T::Array[Condition], default: [] # rotated round by round; empty means one default condition
      const :ruby, T.nilable(T::Array[String]) # command that runs Ruby in the project; nil picks one
      const :workers, T.nilable(Workers) # keep each test process for later rounds; nil means one process per round
      const :leaks, T::Boolean, default: false # report threads tests leave running
      const :state, T::Boolean, default: false # report shared state tests leave changed
      const :trace, T::Boolean, default: false # rerun a flaky test with line tracing to find where failing runs differ
      const :network, T::Boolean, default: false # note the hosts beyond this machine tests connect to
      # How many test files to run at once. Rounds under CPU stress run alone,
      # so stress means the same as with one.
      const :parallel, Integer, default: 1
      # Called with each target whose test is not in its file, and why, which
      # is then skipped while the others run. Without it, run_budget raises
      # Error before any run, so a typo in a name given by hand fails in seconds.
      const :on_missing, T.nilable(T.proc.params(location: String, why: String).void)
    end

    # Gate lets many holders in together, or one alone: run_budget's lanes
    # run calm rounds together, and a round under CPU stress alone, which
    # waits for the calm ones to finish and holds new ones back.
    class Gate
      extend T::Sig

      sig { void }
      def initialize
        @lock = T.let(Mutex.new, Mutex)
        @changed = T.let(ConditionVariable.new, ConditionVariable)
        @shared = T.let(0, Integer)
        @alone = T.let(false, T::Boolean)
        @waiting = T.let(0, Integer) # holders waiting to be alone; new shared holders wait behind them
      end

      # shared runs the block alongside other shared holders.
      sig { type_parameters(:R).params(blk: T.proc.returns(T.type_parameter(:R))).returns(T.type_parameter(:R)) }
      def shared(&blk)
        @lock.synchronize do
          @changed.wait(@lock) while @alone || @waiting.positive?
          @shared += 1
        end
        begin
          yield
        ensure
          @lock.synchronize do
            @shared -= 1
            @changed.broadcast
          end
        end
      end

      # alone runs the block with no other holder.
      sig { type_parameters(:R).params(blk: T.proc.returns(T.type_parameter(:R))).returns(T.type_parameter(:R)) }
      def alone(&blk)
        @lock.synchronize do
          @waiting += 1
          @changed.wait(@lock) while @alone || @shared.positive?
          @waiting -= 1
          @alone = true
        end
        begin
          yield
        ensure
          @lock.synchronize do
            @alone = false
            @changed.broadcast
          end
        end
      end
    end

    # ROUND_GRACE is how many seconds past its share a round may run before it
    # is stopped, at least: enough to start the test process and load the
    # test file the first time.
    ROUND_GRACE = 30.0

    # STOP_AFTER_FAILS ends a test that has failed this many times and never
    # passed, twice under one condition: it is failing, not flaky. Failing
    # once under each condition is not enough: each condition's first round
    # is a new process's first run, where a first-use failure shows.
    STOP_AFTER_FAILS = 3
    # MIN_RUNS_PER_CONDITION is how many runs each condition gets before a flaky
    # test stops, so the report can say which conditions it fails under.
    MIN_RUNS_PER_CONDITION = 20
    # PROBE_RUNS caps the runs of a probe condition (Condition#probe), whose
    # time goes to the others once it has them.
    PROBE_RUNS = 30
    # COLD_RUNS caps the runs of the cold condition: each starts and loads
    # the app anew, and a test that fails when it runs first fails every time.
    COLD_RUNS = 3
    # DIAGNOSE_RUNS_PER_CONDITION is how many runs each condition gets before
    # a flaky test whose cause is still unknown stops: a rare failure needs
    # more runs before one condition stands out.
    DIAGNOSE_RUNS_PER_CONDITION = 100

    # REPLAY_RUNS is how many times a failed run's seed is replayed.
    REPLAY_RUNS = 3

    # TRACE_FAILS is how many failures the traced round of a flaky test aims for.
    TRACE_FAILS = 4
    # MAX_TRACE_RUNS caps the runs in the traced round.
    MAX_TRACE_RUNS = 300
    # TRACE_SLOWDOWN is about how much slower a run is with line tracing.
    TRACE_SLOWDOWN = 5
    # MIN_SUSPECT_SCORE is the Ochiai score a line needs to be a suspect.
    MIN_SUSPECT_SCORE = 0.8
    # MAX_SUSPECTS caps the suspects of each kind: running only in failing runs, and only in passing ones.
    MAX_SUSPECTS = 3

    # LEAK_CALLS is how many calls of a test alone check for leaks: the first
    # measures and starts counting, the next ones count. Each check collects
    # garbage twice and waits for threads, which in a large app costs more
    # than the runs it delays.
    LEAK_CALLS = 3

    # MAX_LEAK_LINES caps how much of a leaked thread's stack is kept.
    MAX_LEAK_LINES = 12

    DRIVERS = T.let({
      rspec: File.expand_path("driver/rspec.rb", __dir__),
      minitest: File.expand_path("driver/minitest.rb", __dir__),
    }.freeze, T::Hash[Symbol, String])

    class << self
      extend T::Sig

      # framework says which test framework runs file: RSpec for *_spec.rb, otherwise Minitest.
      sig { params(file: String).returns(Symbol) }
      def framework(file) = file.end_with?("_spec.rb") ? :rspec : :minitest

      # location joins a file and a test in it: "spec/a_spec.rb:12", "test/a_test.rb:test_x".
      sig { params(file: String, test: String).returns(String) }
      def location(file, test) = test.start_with?("[") ? "#{file}#{test}" : "#{file}:#{test}"

      # split_location splits "spec/a_spec.rb:12", "test/a_test.rb:ATest#test_x" or
      # "spec/a_spec.rb[1:2]" into the file and the test, or returns nil.
      sig { params(text: String).returns(T.nilable([String, String])) }
      def split_location(text)
        m = /\A(.+?\.rb)(?::(.+)|(\[[\d:,]+\]))\z/.match(text.strip)
        return nil unless m

        [T.must(m[1]), T.must(m[2] || m[3])]
      end

      # run runs the tests count times each and returns one Result per test, in
      # the order given. It raises Error if the tests could not be run.
      sig { params(opts: Options).returns(T::Array[Result]) }
      def run(opts)
        raise Error, "no tests given" if opts.tests.empty?
        raise Error, "count must be at least 1, got #{opts.count}" if opts.count < 1

        cond = opts.condition
        command = { "op" => "run", "tests" => opts.tests, "count" => opts.count, "seed" => opts.seed || (Random.new_seed % 0xFFFF) }
        command["same_seed"] = true if opts.same_seed
        command["travel"] = travel_moments if cond.travel
        # Run with its file or with other tests, a thread left running could be
        # any test's, so leaks are checked only for one test run alone.
        # A cold run is the test and nothing else: checks around it would warm what it uses.
        alone = cond.scope == Scope::Alone && opts.tests.size == 1 && !cond.cold
        command["leaks"] = true if opts.leaks && alone
        command["state"] = true if opts.state && alone # likewise for state left changed
        command["network"] = true if opts.network && alone
        command["trace"] = true if opts.trace && !cond.cold
        command["tz"] = other_date_zone if cond.tz
        command["chaos"] = true if cond.chaos
        command["unordered"] = true if cond.unordered
        out = call(opts, command)
        by_test = opts.tests.to_h { |t| [t, Result.new(file: opts.file, test: t)] }
        seconds = out.events.select { |ev| ev["event"] == "timing" }.sum(0.0) { |ev| ev["seconds"].to_f }
        by_test.each_value { |r| r.seconds = seconds }
        out.events.each do |ev|
          r = by_test[ev["test"].to_s]
          next unless r

          case ev["event"]
          when "found"
            r.name = ev["name"].to_s
          when "pass"
            r.passes += 1
          when "skip"
            r.skips += 1
          when "fail"
            r.fails += 1
            r.fail_seeds[cond.to_s] ||= ev["seed"].to_i if ev["seed"]
            if r.first_failure.nil?
              r.first_failure = failure_lines(Array(ev["output"]).map(&:to_s), MAX_FAILURE_LINES)
              r.repro = repro(opts, r, ev["seed"]&.to_s)
            end
            r.cold_repro = repro(opts, r, nil) if cond.cold && r.cold_repro.empty?
          end
        end

        leaks = out.events.find { |ev| ev["event"] == "leaks" }
        state = out.events.find { |ev| ev["event"] == "state" }
        results = opts.tests.map do |t|
          r = T.must(by_test[t])
          r.tallies = [Tally.new(condition: cond, passes: r.passes, fails: r.fails)]
          if leaks && leaks["count"].to_i.positive?
            r.leaked = leaks["count"].to_i
            r.leak_runs = leaks["runs"].to_i # threads are counted from the test's second run in its process
            r.leak = Array(leaks["stack"]).map(&:to_s).first(MAX_LEAK_LINES)
          end
          # One open file a call could be a cache's; one or more per run is a leak.
          if leaks && leaks["files"].to_i.positive? && leaks["files"].to_i >= leaks["runs"].to_i
            r.files_left = leaks["files"].to_i
            r.files_runs = leaks["runs"].to_i
            r.file_left = leaks["file"].to_s
          end
          r.state_left = Array(state["changes"]).map(&:to_s) if state
          r.network = out.events.select { |ev| ev["event"] == "network" }.flat_map { |ev| Array(ev["hosts"]).map(&:to_s) }.uniq
          if (lines = out.events.find { |ev| ev["event"] == "lines" })
            r.suspects = suspects(lines["fails"].to_i, lines["passes"].to_i,
                                  Array(lines["lines"]).map { |path, line, f, p| [path.to_s, line.to_i, f.to_i, p.to_i] })
          end
          r
        end
        missing = results.select { |r| r.runs.zero? && r.skips.zero? }
        if missing.size == results.size && !out.ok
          raise TimedOut, "#{opts.file}: #{out.status} before a run finished" if out.status.start_with?("timed out")

          raise Error, "#{opts.file} failed before running any test: #{out.status}\n#{out.message}".strip
        end
        if missing.size == results.size
          raise Error, "tests not found in #{opts.file}: #{missing.map(&:test).join(", ")}#{why_missing(out.events, missing.map(&:test))}"
        end
        # The others ran: keep their runs, and say on each missing one why it did not.
        missing.each { |r| r.err = "not found in #{opts.file}#{why_missing(out.events, [r.test]).sub(/\A\n\s*[^:]+:/, ":")}" }

        results
      end

      # suspects names the lines where failing runs went differently from
      # passing ones: lines that ran in (nearly) every failing run and in few
      # passing ones, then lines that ran in (nearly) every passing run and in
      # few failing ones, as a failure can come from a branch not taken. Each
      # line is scored with Ochiai, the strongest of the usual spectrum-based
      # fault localization formulas (Abreu et al., 2006): for a failing-run
      # line, f / sqrt(fails * (f + p)), where f and p are the failing and
      # passing runs that ran it. Lines in a row with the same counts are
      # named as one range. It needs at least two runs of each kind.
      sig do
        params(fails: Integer, passes: Integer, lines: T::Array[[String, Integer, Integer, Integer]]).returns(T::Array[String])
      end
      def suspects(fails, passes, lines)
        return [] if fails < 2 || passes < 2

        fail_side = lines.select { |_, _, f, p| f >= 2 && ochiai(f, fails, p) >= MIN_SUSPECT_SCORE }
        pass_side = lines.select { |_, _, f, p| p >= 2 && ochiai(p, passes, f) >= MIN_SUSPECT_SCORE }
        fail_lines = ranges(fail_side).sort_by { |r| [-ochiai(r[3], fails, r[4]), r] }.first(MAX_SUSPECTS)
        pass_lines = ranges(pass_side).sort_by { |r| [-ochiai(r[4], passes, r[3]), r] }.first(MAX_SUSPECTS)
        fail_lines.map { |r| suspect(r, r[4].zero? ? "only when it fails" : "mostly when it fails", fails, passes) } +
          pass_lines.map { |r| suspect(r, r[3].zero? ? "only when it passes" : "mostly when it passes", fails, passes) }
      end

      # suspect describes a range of lines from ranges.
      sig { params(r: [String, Integer, Integer, Integer, Integer], when_: String, fails: Integer, passes: Integer).returns(String) }
      def suspect(r, when_, fails, passes)
        path, first, last, f, p = r
        where = first == last ? "#{path}:#{first}" : "#{path}:#{first}-#{last}"
        "#{where} runs #{when_} (in #{f} of #{fails} failing runs, #{p} of #{passes} passing)"
      end

      # missing returns which of tests are not in file, after loading it without
      # running any test, like `go test -list`. It raises Error if the file does not load.
      # Found tests' names are stored in names, and why the others were not
      # found, when the driver says, in whys, both by test.
      sig do
        params(dir: String, file: String, tests: T::Array[String], names: T::Hash[String, String], whys: T::Hash[String, String],
               ruby: T.nilable(T::Array[String]), cancel: T.nilable(Cancel), workers: T.nilable(Workers)).returns(T::Array[String])
      end
      def missing(dir, file, tests, names: {}, whys: {}, ruby: nil, cancel: nil, workers: nil)
        # Listed by the worker that runs the whole file, which later rounds reuse.
        opts = Options.new(dir: dir, file: file, tests: tests, count: 1, ruby: ruby, cancel: cancel, workers: workers,
                           condition: Condition.new(scope: Scope::WithFile))
        out = call(opts, { "op" => "list", "tests" => tests })
        found = out.events.select { |ev| ev["event"] == "found" }
        raise Error, "listing tests in #{file}: #{out.status}\n#{out.message}".strip if found.empty? && !out.ok

        found.each { |ev| names[ev["test"].to_s] = ev["name"].to_s }
        out.events.each { |ev| whys[ev["test"].to_s] = ev["why"].to_s if ev["event"] == "missing" && ev["why"] }
        tests.reject { |t| names.key?(t) }
      end

      # stress keeps n CPUs busy until the returned proc is called. The busy
      # loops are separate processes, since Ruby threads hold one lock and would
      # keep only one CPU busy. They compete with the test process for CPU time,
      # delaying its threads and timers the way a loaded CI machine does.
      sig { params(n: Integer).returns(T.proc.void) }
      def stress(n)
        pids = Array.new(n) do
          Process.spawn(RbConfig.ruby, "-e", "x = 0; loop { x = (x + 1) & 0xffff }",
                        in: File::NULL, out: File::NULL, err: File::NULL)
        end
        lambda do
          pids.each { |pid| Process.kill("KILL", pid) rescue nil } # rubocop:disable Style/RescueModifier
          pids.each { |pid| Process.wait(pid) rescue nil } # rubocop:disable Style/RescueModifier
        end
      end

      # travel_moments are where the travel condition moves the clock, in
      # turn: the last half minute of the day, noon on the last day of the
      # month, noon on the next 31st that a shorter month follows, and the last
      # half minute of the year, in the local time zone, as seconds since the epoch.
      sig { params(now: Time).returns(T::Array[Float]) }
      def travel_moments(now = Time.now)
        require "date"
        today = now.to_date
        at = ->(d, h, m, s) { Time.new(d.year, d.month, d.day, h, m, s).to_f }
        month_end = Date.new(today.year, today.month, -1)
        thirty_first = (0..12).lazy.map { |i| today >> i }.map { |d| Date.new(d.year, d.month, -1) }
                              .find { |d| d.day == 31 && (d >> 1).day < 31 && d >= today }
        [at.call(today, 23, 59, 30), at.call(month_end, 12, 0, 0), at.call(T.must(thirty_first), 12, 0, 0),
         at.call(Date.new(today.year, 12, 31), 23, 59, 30)]
      end

      # other_date_zone is a time zone whose date differs from UTC's at time
      # at: 12 hours behind before noon UTC, 14 hours ahead from noon. (POSIX
      # Etc zones count the other way round: Etc/GMT+12 is UTC-12.)
      sig { params(at: Time).returns(String) }
      def other_date_zone(at = Time.now.utc) = at.utc.hour < 12 ? "Etc/GMT+12" : "Etc/GMT-14"

      # cpus is the number of CPUs to keep busy under stress.
      sig { returns(Integer) }
      def cpus
        require "etc"
        Etc.nprocessors
      end

      # parallel_project? reports whether the project at dir runs its tests in
      # parallel processes (parallel_tests, flatware, turbo_tests, or Rails'
      # parallelize), where two copies of a test running at once is normal.
      sig { params(dir: String).returns(T::Boolean) }
      def parallel_project?(dir)
        lock = File.join(dir, "Gemfile.lock")
        return true if File.exist?(lock) && File.read(lock).match?(/^\s+(parallel_tests|flatware|turbo_tests) /)

        %w[test/test_helper.rb spec/rails_helper.rb spec/spec_helper.rb].any? do |f|
          path = File.join(dir, f)
          File.exist?(path) && File.read(path).match?(/^\s*parallelize\(/)
        end
      end

      # ruby_command is how to run Ruby in the project at dir: through Bundler
      # when it has a Gemfile, so its gems load as they do in its own test runs.
      sig { params(dir: String).returns(T::Array[String]) }
      def ruby_command(dir)
        File.exist?(File.join(dir, "Gemfile")) ? %w[bundle exec ruby] : [RbConfig.ruby]
      end

      # run_budget spends about budget.total seconds rerunning the targets, in
      # budget.parallel lanes, each taking one test file's targets at a time.
      # Each target gets a share of the time left when its turn comes, in
      # proportion to its weight among the targets left (times the lanes that
      # share that time), so time one test does not use (it is fast, or
      # settled early) goes to the tests after it. Rounds under CPU stress run
      # with no other lane running. Within its share a test runs in rounds, rotating through
      # the conditions and sized from the time per run measured under each, so
      # fast tests get many runs and slow ones few, up to budget.max_runs each.
      #
      # Tests are checked before any run, so a typo or a file that does not load
      # fails in seconds, not after the budget; with budget.on_missing, a test
      # not in its file is skipped instead, and a file that does not load gives
      # its tests err. A test that errors later gets err set and the rest still run. If cancel fires, run_budget returns the
      # results so far along with the reason (a String); otherwise the reason is nil.
      sig { params(targets: T::Array[Target], budget: Budget, cancel: T.nilable(Cancel)).returns([T::Array[Result], T.nilable(String)]) }
      def run_budget(targets, budget, cancel: nil)
        raise Error, "budget must be positive, got #{budget.total}" unless budget.total.positive?
        raise Error, "max runs must be at least 1, got #{budget.max_runs}" if budget.max_runs < 1

        conditions = budget.conditions.empty? ? [Condition.new] : budget.conditions
        # Listing loads the app and the test files, which is part of the budget.
        deadline = now + budget.total
        lanes = [budget.parallel, 1].max
        # The files whose turn comes first keep the worker that listed them; the others are started again when their turn comes.
        first = targets.map { |t| [t.dir, t.file] }.uniq.first(lanes)
        names, left_out = check_targets(targets, ruby: budget.ruby, cancel: cancel, workers: budget.workers, on_missing: budget.on_missing,
                                        keep: first)
        gate = Gate.new
        lock = Mutex.new
        results = T.let(Array.new(targets.size), T::Array[T.nilable(Result)])
        # A file's targets run in one lane, in order: they share its worker.
        left_out.each { |i, err| results[i] = Result.new(file: T.must(targets[i]).file, test: T.must(targets[i]).test, err: err) unless err.empty? }
        queue = targets.each_with_index.reject { |_, i| left_out.key?(i) }.group_by { |t, _| [t.dir, t.file] }.values
        weight_left = targets.each_with_index.sum { |t, i| left_out.key?(i) ? 0.0 : t.weight }
        targets_left = targets.size - left_out.size
        stopped = T.let(nil, T.nilable(String))
        work = lambda do
          loop do
            group = lock.synchronize { stopped ? nil : queue.shift }
            break unless group

            group.each do |t, i|
              # Past the deadline, a test is not started: one round each of
              # thousands would run for hours. It is reported as not run.
              if now >= deadline
                results[i] = Result.new(file: t.file, test: t.test, name: names.fetch([t.dir, t.file, t.test], ""))
                next
              end
              # Its weight's part of the time left, times the lanes that share it.
              share = lock.synchronize do
                part = (deadline - now) * t.weight / weight_left * [lanes, targets_left].min
                weight_left -= t.weight
                targets_left -= 1
                [part, deadline - now].min
              end
              r = Result.new(file: t.file, test: t.test, name: names.fetch([t.dir, t.file, t.test], ""))
              begin
                run_for(r, t, share, budget, conditions, cancel, gate)
              rescue Cancelled => e
                lock.synchronize do
                  stopped ||= e.message
                  results[i] = r if r.runs.positive? || r.skips.positive?
                end
                break
              rescue Error => e
                r.err = e.message
              ensure
                budget.workers&.release(t.dir, t.file, [t.test])
              end
              results[i] = r
            end
            t, = group.first
            budget.workers&.release_file(t.dir, t.file) if t
          end
        end
        n = [lanes, queue.size].min
        if n <= 1
          work.call
        else
          Array.new(n) do
            Thread.new do
              Thread.current.report_on_exception = false
              work.call
            end
          end.each(&:join)
        end
        [results.compact, stopped]
      end

      # now is a monotonic clock in seconds.
      sig { returns(Float) }
      def now = Process.clock_gettime(Process::CLOCK_MONOTONIC).to_f

      private

      # check_targets lists each file's targets in one call, and returns the
      # found tests' names by [dir, file, test], and the targets not to run, by
      # index, with the err to report for each ("" for none). Without
      # on_missing it raises Error if any target's test is not in its file or
      # a file does not load; with it, each missing test is passed to
      # on_missing and skipped, and the targets in a file that does not load
      # get its error, so one bad file does not stop the others.
      # The worker that lists a file is ended afterwards unless [dir, file] is in keep.
      sig do
        params(targets: T::Array[Target], ruby: T.nilable(T::Array[String]), cancel: T.nilable(Cancel), workers: T.nilable(Workers),
               on_missing: T.nilable(T.proc.params(location: String, why: String).void), keep: T::Array[[String, String]])
          .returns([T::Hash[[String, String, String], String], T::Hash[Integer, String]])
      end
      def check_targets(targets, ruby:, cancel:, workers:, on_missing: nil, keep: [])
        names = T.let({}, T::Hash[[String, String, String], String])
        left_out = T.let({}, T::Hash[Integer, String])
        targets.each_with_index.group_by { |t, _| [t.dir, t.file] }.each do |(dir, file), ts|
          found = T.let({}, T::Hash[String, String])
          whys = T.let({}, T::Hash[String, String])
          begin
            missing = missing(dir, file, ts.map { |t, _| t.test }.uniq, names: found, whys: whys, ruby: ruby, cancel: cancel, workers: workers)
            workers&.release_file(dir, file) unless keep.include?([dir, file])
          rescue Error => e
            raise unless on_missing

            ts.each { |_, i| left_out[i] = e.message }
            next
          end
          unless missing.empty?
            raise Error, "tests not found in #{file}: #{missing.join(", ")}#{missing.map { |m| whys[m] && "\n  #{m}: #{whys[m]}" }.compact.join}" unless on_missing

            ts.each do |t, i|
              next unless missing.include?(t.test)

              left_out[i] = ""
              on_missing.call(location(file, t.test), whys[t.test] || "not found")
            end
          end
          found.each { |test, name| names[[dir, file, test]] = name }
        end
        [names, left_out]
      end

      # run_for runs one target within share seconds, adding its runs to total.
      sig do
        params(total: Result, t: Target, share: Float, b: Budget, conditions: T::Array[Condition], cancel: T.nilable(Cancel), gate: Gate).void
      end
      def run_for(total, t, share, b, conditions, cancel, gate = Gate.new)
        n = conditions.size
        cap_per = [b.max_runs / n, 1].max # runs allowed per condition, so the total stays within max_runs
        caps = conditions.map do |c|
          if c.cold then [COLD_RUNS, cap_per].min
          elsif c.probe then [PROBE_RUNS, cap_per].min
          else cap_per
          end
        end
        per_run = T.let(Array.new(n, 0.0), T::Array[Float]) # measured seconds per run under each condition; 0 = not yet
        overhead = T.let(Array.new(n, 0.0), T::Array[Float]) # measured seconds to start the test process and load the tests
        runs = T.let(Array.new(n, 0), T::Array[Integer])
        start = now
        round_budget = 0.0
        round = 0
        leak_calls = 0
        loop do
          ci = round % n
          if ci.zero? # a new cycle: split what is left evenly between the conditions still running
            active = runs.each_index.count { |i| T.must(runs[i]) < T.must(caps[i]) }
            round_budget = (share - (now - start)) / [active, 1].max
          end
          left = share - (now - start)
          one = T.must(per_run[ci]) + T.must(overhead[ci]) # time for a round of one run
          break if round.positive? && left <= 0
          if T.must(per_run[ci]).positive? && left < one && T.must(runs[ci]) < T.must(caps[ci])
            # Too slow for what is left, but a cheaper condition may still fit:
            # stop this one, not the test.
            caps[ci] = T.must(runs[ci])
            break if all_at(runs, caps, cap_per)

            round += 1
            next
          end

          round += 1
          count = 1 # first run under a condition measures it, and how long loading takes
          if T.must(per_run[ci]).positive?
            count = [1, ((round_budget - T.must(overhead[ci])) / T.must(per_run[ci])).to_i].max
          end
          count = 1 if conditions[ci]&.cold # each run starts the app anew, so a round of one keeps the budget honest
          count = [count, T.must(caps[ci]) - T.must(runs[ci])].min
          if count < 1
            break if all_at(runs, caps, cap_per)

            next
          end

          cond = T.must(conditions[ci])
          # Leaks are checked for the test alone (see run), in its first LEAK_CALLS such calls, until both kinds are seen.
          check_leaks = b.leaks && (total.leaked.zero? || total.files_left.zero?) && leak_calls < LEAK_CALLS &&
                        cond.scope == Scope::Alone && !cond.cold
          leak_calls += 1 if check_leaks
          round_start = now
          begin
            rs, took = through(gate, cond) do
              round_start = now # after any wait at the gate
              [run(Options.new(
                dir: t.dir, file: t.file, tests: [t.test], count: count,
                condition: cond, ruby: b.ruby, cancel: cancel, workers: b.workers,
                leaks: check_leaks,
                state: b.state && total.state_left.empty?, network: b.network,
                # What is left of the share, with time to load the test the
                # first time: a slow or hung round must not run far past it.
                timeout: [left, 0.0].max + [ROUND_GRACE, 2 * one].max
              )), now - round_start]
            end
          rescue Unavailable => e
            total.wall += now - round_start
            total.notes << e.message
            caps[ci] = T.must(runs[ci])
            break if all_at(runs, caps, cap_per)

            next
          rescue TimedOut => e
            total.wall += now - round_start
            # Its runs under other conditions still count; with none, it could not be checked.
            raise Error, "#{e.message}: a single run takes longer than its #{Format.duration(share.round(1))} share of the budget; " \
                         "give it a larger -budget, or run it with -count" if total.runs.zero? && total.skips.zero?

            total.notes << "#{cond}: stopped, a round took longer than its share of the budget"
            caps[ci] = T.must(runs[ci])
            break if all_at(runs, caps, cap_per)

            next
          end
          # On cancel run raises Cancelled, dropping this round: the test killed
          # mid-run may show as a failure it never had.
          r = T.must(rs[0])
          inside = r.seconds.positive? ? [r.seconds, took].min : took
          per_run[ci] = [inside / count, 1e-6].max
          overhead[ci] = took - inside
          runs[ci] = T.must(runs[ci]) + count
          total.add(r)
          total.wall += took

          if total.status == "skipped"
            break # it skips itself here, e.g. needs an env var; rerunning shows nothing
          elsif total.fails >= STOP_AFTER_FAILS && total.passes.zero? && total.tallies.any? { |x| !x.condition.cold && x.fails >= 2 }
            break # failing: and not only on each process's first run, which every condition's first round is
          elsif total.status == "flaky" && all_at(runs, caps, MIN_RUNS_PER_CONDITION) && Diagnose.explain(total)&.cause != "unknown"
            break # flaky, every condition has had enough runs to compare, and the cause stands out
          elsif total.status == "flaky" && all_at(runs, caps, DIAGNOSE_RUNS_PER_CONDITION)
            break # flaky, and no cause stood out after many runs
          elsif all_at(runs, caps, cap_per)
            break
          end
        end
        return unless total.status == "flaky"

        replay(total, t, b, conditions, cancel, gate)
        return unless b.trace


        # What is left of the share, but at least a quarter of it: where a
        # flaky test goes wrong is worth more than more runs of the tests after it.
        localize(total, t, [share - (now - start), share / 4].max, b, conditions, per_run, cancel, gate)
      end

      # all_at reports whether every condition has n runs, or its cap if lower.
      sig { params(runs: T::Array[Integer], caps: T::Array[Integer], n: Integer).returns(T::Boolean) }
      def all_at(runs, caps, n) = runs.each_index.all? { |i| T.must(runs[i]) >= [n, T.must(caps[i])].min }

      # localize reruns a flaky test with line tracing, under the condition it
      # failed most under, for about enough runs to see TRACE_FAILS failures,
      # within seconds, and sets total.suspects from them. per_run is the
      # seconds a run took under each condition, untraced.
      sig do
        params(total: Result, t: Target, seconds: Float, b: Budget, conditions: T::Array[Condition], per_run: T::Array[Float],
               cancel: T.nilable(Cancel), gate: Gate).void
      end
      def localize(total, t, seconds, b, conditions, per_run, cancel, gate = Gate.new)
        # Not cold: tracing needs many runs in one process, and a cold failure says where it differs already.
        ci = conditions.each_index.reject { |i| conditions[i]&.cold }.max_by do |i|
          tally = total.tallies.find { |x| x.condition == conditions[i] }
          tally ? tally.fails.to_f / [tally.passes + tally.fails, 1].max : 0.0
        end
        return if ci.nil?

        cond = T.must(conditions[ci])
        tally = total.tallies.find { |x| x.condition == cond }
        return if tally.nil? || tally.fails.zero?

        rate = tally.fails.to_f / (tally.passes + tally.fails)
        count = [(TRACE_FAILS / rate).ceil, 10].max
        affordable = (seconds / [TRACE_SLOWDOWN * T.must(per_run[ci]), 1e-6].max).to_i
        count = [count, affordable, MAX_TRACE_RUNS].min # past max_runs: these runs are for the diagnosis
        return if count < 4

        r = through(gate, cond) do
          T.must(run(Options.new(
            dir: t.dir, file: t.file, tests: [t.test], count: count, condition: cond, ruby: b.ruby, cancel: cancel,
            workers: b.workers, trace: true, timeout: [2 * seconds, 60.0].max
          )).first)
        end
        total.add(r)
      rescue Error
        nil # the runs so far stand; tracing only adds detail
      end

      # replay reruns a failed run's seed REPLAY_RUNS times, under a condition
      # that runs the test alone (with its file, the seed also sets the order,
      # so a test order failure would replay too) and as one copy (a second
      # copy gets another seed), and that
      # fails in under half its runs, and sets total.seed_replay. A test that
      # fails every time with that seed and rarely with others fails on random
      # data. The replayed runs are not added to total: they are not a sample.
      sig { params(total: Result, t: Target, b: Budget, conditions: T::Array[Condition], cancel: T.nilable(Cancel), gate: Gate).void }
      def replay(total, t, b, conditions, cancel, gate)
        # A timing or scheduling failure seldom fails every replay; the seed's does.
        cond = conditions.find do |c|
          next false unless c.scope == Scope::Alone && !c.pair && !c.cold && total.fail_seeds.key?(c.to_s)

          tally = total.tallies.find { |x| x.condition == c }
          tally && tally.fails * 2 < tally.passes + tally.fails
        end
        return unless cond

        seed = total.fail_seeds.fetch(cond.to_s)
        r = through(gate, cond) do
          T.must(run(Options.new(
            dir: t.dir, file: t.file, tests: [t.test], count: REPLAY_RUNS, condition: cond, ruby: b.ruby, cancel: cancel,
            workers: b.workers, seed: seed, same_seed: true, timeout: 60.0
          )).first)
        end
        total.seed_replay = [seed, r.fails, r.runs]
      rescue Error
        nil # the runs so far stand
      end

      # through runs a round under cond through gate: alone under CPU stress, else alongside other lanes.
      sig do
        type_parameters(:R).params(gate: Gate, cond: Condition, blk: T.proc.returns(T.type_parameter(:R))).returns(T.type_parameter(:R))
      end
      def through(gate, cond, &blk) = cond.stress ? gate.alone(&blk) : gate.shared(&blk)

      # ochiai scores a line that ran in hit of the runs of one kind (total of
      # them) and in other runs of the other kind.
      sig { params(hit: Integer, total: Integer, other: Integer).returns(Float) }
      def ochiai(hit, total, other) = hit / Math.sqrt(total * (hit + other).to_f)

      # ranges joins lines in a row in one file with the same counts:
      # [path, first, last, failing runs, passing runs].
      sig do
        params(lines: T::Array[[String, Integer, Integer, Integer]]).returns(T::Array[[String, Integer, Integer, Integer, Integer]])
      end
      def ranges(lines)
        out = T.let([], T::Array[[String, Integer, Integer, Integer, Integer]])
        lines.sort.each do |path, line, f, p|
          last = out.last
          if last && last[0] == path && last[2] == line - 1 && last[3] == f && last[4] == p
            last[2] = line
          else
            out << [path, line, line, f, p]
          end
        end
        out
      end

      # Output is what a driver did for one call.
      class Output < T::Struct
        const :events, T::Array[T::Hash[String, T.untyped]]
        const :ok, T::Boolean
        const :status, String
        const :message, String # stderr and load errors, for when it could not run
      end

      # call sends command to the worker for opts, under opts' condition, and
      # returns what it did. Without opts.workers it starts a process for this
      # call alone.
      sig { params(opts: Options, command: T::Hash[String, T.untyped]).returns(Output) }
      def call(opts, command)
        return call_cold(opts, command) if opts.condition.cold && command["op"] == "run"

        pool = opts.workers || Workers.new(preload: false) # one process anyway, so nothing to share
        begin
          w = pool.get(opts.dir, opts.file, opts.condition.scope, opts.tests, opts.ruby, cancel: opts.cancel)
          stop_stress = opts.condition.stress && command["op"] == "run" ? stress(cpus) : nil
          begin
            if opts.condition.pair && command["op"] == "run"
              return call_pair(opts, command, w, pool)
            end

            reply = w.call(command, timeout: opts.timeout, cancel: opts.cancel)
          ensure
            stop_stress&.call
          end
          Output.new(events: reply.events, ok: reply.ok, status: reply.status, message: reply.ok ? "" : w.message(reply.events))
        ensure
          pool.close unless opts.workers
        end
      end

      # call_pair sends command to w and, at the same time, to a second copy
      # of it with another seed, and returns both copies' events as one call's.
      sig { params(opts: Options, command: T::Hash[String, T.untyped], w: Worker, pool: Workers).returns(Output) }
      def call_pair(opts, command, w, pool)
        if (why = pool.unavailable(opts.dir))
          raise Unavailable, why
        end

        twin = pool.get(opts.dir, opts.file, opts.condition.scope, opts.tests, opts.ruby, cancel: opts.cancel, copy: 1)
        other = command.merge("seed" => (command.fetch("seed") + 7919) % 0xFFFF)
        thread = Thread.new do
          Thread.current.report_on_exception = false
          twin.call(other, timeout: opts.timeout, cancel: opts.cancel)
        end
        first = w.call(command, timeout: opts.timeout, cancel: opts.cancel)
        second = T.let(thread.value, Worker::Reply)
        no_database!(opts, pool, first, second, twin)
        ok = first.ok && second.ok
        # Each copy ends with its own timing, the time its runs took; the
        # copies ran at the same time, so one copy's is the call's.
        events = first.events + second.events.reject { |ev| ev["event"] == "timing" }
        message = ok ? "" : [(w.message(first.events) unless first.ok), (twin.message(second.events) unless second.ok)].compact.join("\n")
        Output.new(events: events, ok: ok, status: first.ok ? second.status : first.status, message: message)
      end

      # no_database! raises Unavailable, and remembers it for dir, when the
      # second copy failed on a missing database and the first did not fail
      # on one: the project has no test database for TEST_ENV_NUMBER=2.
      sig { params(opts: Options, pool: Workers, first: Worker::Reply, second: Worker::Reply, twin: Worker).void }
      def no_database!(opts, pool, first, second, twin)
        text = lambda do |reply, worker|
          fails = reply.events.select { |ev| ev["event"] == "fail" }.flat_map { |ev| Array(ev["output"]).map(&:to_s) }
          [*fails, (worker.message(reply.events) unless reply.ok)].compact.join("\n")
        end
        two = text.call(second, twin)
        return unless (m = NO_DATABASE.match(two))
        return if NO_DATABASE.match?(text.call(first, twin))

        env = Workers.copy_env(1)
        why = "pair: not run, a second copy with TEST_ENV_NUMBER=#{env["TEST_ENV_NUMBER"]} has no test database (#{m[0]}); " \
              "create it as parallel_tests does (rake parallel:create parallel:prepare) to check tests run in parallel"
        pool.mark_unavailable(opts.dir, why)
        raise Unavailable, why
      end

      # call_cold runs command's count runs each in a new process started for
      # it alone, never forked from a preloader, with the run's own seed, and
      # returns their events as one call's.
      sig { params(opts: Options, command: T::Hash[String, T.untyped]).returns(Output) }
      def call_cold(opts, command)
        cmd = [*(opts.ruby || ruby_command(opts.dir)), T.must(DRIVERS[framework(opts.file)]),
               JSON.generate("file" => opts.file, "scope" => Scope::Alone.serialize)]
        events = T.let([], T::Array[T::Hash[String, T.untyped]])
        timeout = opts.timeout
        deadline = timeout ? now + timeout : nil
        command.fetch("count").times do |i|
          left = deadline && (deadline - now)
          break if left && left <= 0 && i.positive?

          w = Worker.spawn(cmd, opts.dir)
          begin
            reply = w.call(command.merge("count" => 1, "seed" => (command.fetch("seed") + i) % 0xFFFF), timeout: left, cancel: opts.cancel)
            events.concat(reply.events.reject { |ev| ev["event"] == "done" })
            unless reply.ok
              return Output.new(events: events, ok: false, status: reply.status, message: w.message(reply.events))
            end
          ensure
            w.close
          end
        end
        Output.new(events: events, ok: true, status: "", message: "")
      end

      # why_missing explains why tests were not found, from the driver's notes.
      sig { params(events: T::Array[T::Hash[String, T.untyped]], tests: T::Array[String]).returns(String) }
      def why_missing(events, tests)
        notes = events.select { |ev| ev["event"] == "missing" && tests.include?(ev["test"].to_s) && ev["why"] }
        notes.map { |ev| "\n  #{ev["test"]}: #{ev["why"]}" }.join
      end

      # repro returns a command that replays the call that failed. With the
      # whole file it is the framework's own command with the seed of the
      # failed run, which replays the order; alone, it is flakegate itself.
      # Timing flakes may still need a few tries.
      sig { params(opts: Options, r: Result, seed: T.nilable(String)).returns(String) }
      def repro(opts, r, seed)
        cond = opts.condition
        bundle = File.exist?(File.join(opts.dir, "Gemfile")) ? "bundle exec " : ""
        parts = if cond.cold
                  # The framework's own command is a cold run: the test first and alone in a new process.
                  if framework(opts.file) == :rspec
                    ["#{bundle}rspec #{r.location}"]
                  else
                    ["#{bundle}ruby -Itest #{opts.file}", "--name '/#{Regexp.escape(r.name.split("#").last.to_s.split(" and ").first.to_s)}\\z/'"]
                  end
                elsif cond.scope == Scope::WithFile
                  if framework(opts.file) == :rspec
                    ["#{bundle}rspec #{opts.file}", "--seed #{seed}"]
                  else
                    ["#{bundle}ruby -Itest #{opts.file}", "--seed #{seed}"]
                  end
                else
                  ["flakegate -test '#{r.location}'", "-count #{opts.count}", *("-condition #{cond}" if cond != Condition.new), *("-seed #{seed}" if seed && opts.same_seed)]
                end
        parts.unshift("flakegate stress --") if cond.stress && cond.scope == Scope::WithFile
        parts.join(" ")
      end
    end
  end
end
