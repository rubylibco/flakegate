# typed: strict
# frozen_string_literal: true

module Flakegate
  module Runner
    # GroupTest is a test as a shuffled run of a group reports it.
    class GroupTest < T::Struct
      extend T::Sig

      const :key, String # the framework's key: an RSpec id ("./spec/a_spec.rb[1:2]") or "Class#test_name"
      const :file, String # relative to the project, e.g. "spec/a_spec.rb"
      const :line, Integer
      const :name, String # what the framework calls it

      # location is where it is defined, e.g. "spec/a_spec.rb:12".
      sig { returns(String) }
      def location = "#{file}:#{line}"

      # test is the test as Options takes it: the RSpec id within its file, or "Class#test_name".
      sig { returns(String) }
      def test = key[/\[[\d:,]+\]\z/] || key
    end

    # OrderDep is a test that fails when another test runs before it in the same
    # process, and passes on its own: the other test leaves behind state, such as
    # a global, a class attribute, a cache, an env var or a database row, that the
    # victim depends on.
    class OrderDep < T::Struct
      const :group, String # the directory whose tests ran together, e.g. "spec/models"
      const :victim, GroupTest # the test that fails
      prop :polluter, T.nilable(GroupTest) # the test that, run before it, makes it fail; nil if no single one was found
      const :failure, T::Array[String] # the victim's output from a failing run
      prop :repro, String # a command whose order makes the victim fail
    end

    # Order checks for order-dependent tests among the tests in a directory.
    # Where Go's flakegate runs a package's tests together, this runs a
    # directory's test files (with its subdirectories) together, in one process.
    class Order < T::Struct
      extend T::Sig

      const :workers, Workers # each check is a short run of the whole group, in a new process
      const :ruby, T.nilable(T::Array[String]), default: nil # command that runs Ruby in the project; nil picks one
      const :cancel, T.nilable(Cancel), default: nil
      # isolated is how many runs on its own a victim must pass to rule out that it is just flaky.
      const :isolated, Integer, default: 20
      # covered is how many times each test of a set must have run before the
      # victim, without it failing, to decide the set does not make it fail.
      const :covered, Integer, default: 2

      # MAX_TRIES caps the shuffled runs fails_with makes for one set of tests.
      MAX_TRIES = 40

      # OutOfTime is raised when the share runs out mid-run.
      class OutOfTime < StandardError; end

      # GroupRun is one run of some of a group's tests in one process.
      class GroupRun < T::Struct
        extend T::Sig

        const :seed, Integer
        prop :order, T::Array[String], default: [] # tests' keys in the order they ran
        prop :failed, T::Array[String], default: [] # keys of the tests that failed, in order
        prop :output, T::Hash[String, T::Array[String]], default: {} # each failed test's output
        prop :tests, T::Hash[String, GroupTest], default: {} # every test that ran, by key

        sig { params(key: String).returns(T::Boolean) }
        def fails?(key) = output.key?(key)

        # before returns the keys of the tests that ran before key.
        sig { params(key: String).returns(T::Array[String]) }
        def before(key)
          i = order.index(key)
          i ? T.must(order[0...i]) : []
        end
      end

      # find_order_deps runs the fw tests in group together, in shuffled orders,
      # for about share seconds. When a test fails there, it checks that the
      # same order fails again, that the test passes on its own, and then
      # narrows the tests that ran before it down to the one that makes it
      # fail. Each victim is reported once. It returns what it found and, if
      # the group could not be run, why.
      sig { params(dir: String, group: String, fw: Symbol, share: Float).returns([T::Array[OrderDep], T.nilable(String)]) }
      def find_order_deps(dir, group, fw, share)
        deadline = Runner.now + share
        deps = T.let([], T::Array[OrderDep])
        checked = T.let({}, T::Hash[String, T::Boolean]) # victims already looked at
        while Runner.now < deadline
          run = run_once(dir, group, fw, [], nil, deadline)
          break if run.order.empty? # nothing to shuffle

          run.failed.each do |victim|
            next if checked[victim] || Runner.now >= deadline

            checked[victim] = true
            dep = check(dir, group, fw, victim, run, deadline)
            deps << dep if dep
          end
        end
        [deps, nil]
      rescue OutOfTime
        [deps || [], nil] # the share ran out mid-run: keep what was found
      rescue Error => e
        [deps || [], e.message]
      end

      # run_once runs the group's tests (all of them, or just keys) once, shuffled with seed (a new one if nil).
      sig do
        params(dir: String, group: String, fw: Symbol, keys: T::Array[String], seed: T.nilable(Integer),
               deadline: Float).returns(GroupRun)
      end
      def run_once(dir, group, fw, keys, seed, deadline)
        left = deadline - Runner.now
        raise OutOfTime unless left.positive?

        run = GroupRun.new(seed: seed || Random.rand(1..0xFFFF))
        w = workers.fresh(dir, group, fw, ruby, cancel: cancel)
        begin
          reply = w.call({ "op" => "shuffle", "tests" => keys, "seed" => run.seed }, timeout: left, cancel: cancel)
          message = reply.ok ? "" : w.message(reply.events)
        ensure
          w.close
        end
        raise OutOfTime if !reply.ok && reply.status.start_with?("timed out")

        reply.events.each do |ev|
          next unless %w[pass fail skip].include?(ev["event"])

          key = ev["test"].to_s
          run.order << key
          run.tests[key] = GroupTest.new(key: key, file: ev["file"].to_s, line: ev["line"].to_i, name: ev["name"].to_s)
          next unless ev["event"] == "fail"

          run.failed << key
          run.output[key] = Runner.failure_lines(Array(ev["output"]).map(&:to_s), MAX_FAILURE_LINES)
        end
        raise Error, "running the tests in #{group}: #{reply.status}\n#{message}".strip if run.order.empty? && !reply.ok

        run
      end

      private

      # check decides whether victim, which failed in run, is order-dependent, and if so finds its polluter.
      sig do
        params(dir: String, group: String, fw: Symbol, victim: String, run: GroupRun, deadline: Float).returns(T.nilable(OrderDep))
      end
      def check(dir, group, fw, victim, run, deadline)
        # The same seed over the same tests gives the same order: it must fail again.
        again = run_once(dir, group, fw, [], run.seed, deadline)
        return nil unless again.fails?(victim)
        # On its own it must pass, or it is just flaky and the rerun check reports it.
        return nil unless passes_alone?(dir, T.must(run.tests[victim]), deadline)

        dep = OrderDep.new(group: group, victim: T.must(run.tests[victim]), failure: run.output.fetch(victim),
                           repro: repro(dir, group, fw, [], run.seed))
        narrow(dir, group, fw, dep, run, deadline)
        dep
      end

      # passes_alone? runs the test on its own isolated times, and reports whether every run passed.
      sig { params(dir: String, t: GroupTest, deadline: Float).returns(T::Boolean) }
      def passes_alone?(dir, t, deadline)
        r = T.must(Runner.run(Options.new(dir: dir, file: t.file, tests: [t.test], count: isolated, ruby: ruby,
                                          cancel: cancel, workers: workers, timeout: [deadline - Runner.now, 0.001].max)).first)
        raise OutOfTime if Runner.now >= deadline

        r.fails.zero? && r.runs.positive?
      ensure
        workers.release(dir, t.file, [t.test])
      end

      # narrow narrows the tests that ran before the victim, half at a time,
      # keeping a half that still makes it fail, and sets dep's polluter if
      # one test remains that does. Running out of time leaves it unset.
      sig { params(dir: String, group: String, fw: Symbol, dep: OrderDep, run: GroupRun, deadline: Float).void }
      def narrow(dir, group, fw, dep, run, deadline)
        victim = dep.victim.key
        suspects = run.before(victim)
        while suspects.size > 1 && Runner.now < deadline
          half = T.must(suspects[0, suspects.size / 2])
          if fails_with(dir, group, fw, victim, half, deadline).first
            suspects = half
            next
          end
          rest = T.must(suspects[(suspects.size / 2)..])
          # Neither half alone: it needs tests from both, or a rare order, so there is no single polluter.
          return unless fails_with(dir, group, fw, victim, rest, deadline).first

          suspects = rest
        end
        return unless suspects.size == 1 && Runner.now < deadline

        hit, seed = fails_with(dir, group, fw, victim, suspects, deadline)
        return unless hit && seed

        polluter = T.must(suspects.first)
        dep.polluter = run.tests[polluter]
        dep.repro = repro(dir, group, fw, [polluter, victim], seed)
      rescue OutOfTime, Error
        nil # keep the victim; narrowing it down was cut short
      end

      # fails_with reports whether victim fails in shuffled runs with just the
      # given tests and itself, and the seed of a failing run. Shuffling puts a
      # test before the victim in only some runs, so it runs until each test has
      # run before the victim covered times, reading the order of each run.
      sig do
        params(dir: String, group: String, fw: Symbol, victim: String, keys: T::Array[String],
               deadline: Float).returns([T::Boolean, T.nilable(Integer)])
      end
      def fails_with(dir, group, fw, victim, keys, deadline)
        set = [*keys, victim]
        covered = Hash.new(0)
        MAX_TRIES.times do
          run = run_once(dir, group, fw, set, nil, deadline)
          return [true, run.seed] if run.fails?(victim)

          run.before(victim).each { |k| covered[k] += 1 }
          return [false, nil] if keys.all? { |k| covered[k] >= self.covered }
        end
        [false, nil]
      end

      # repro is the framework's own command that runs the group's tests (or
      # just keys) in the order seed gives them, which made the victim fail.
      sig { params(dir: String, group: String, fw: Symbol, keys: T::Array[String], seed: Integer).returns(String) }
      def repro(dir, group, fw, keys, seed)
        bundle = File.exist?(File.join(dir, "Gemfile")) ? "bundle exec " : ""
        if fw == :rspec
          what = keys.empty? ? group : keys.map { |k| "'#{k}'" }.join(" ")
          return "#{bundle}rspec #{what} --seed #{seed}"
        end
        load = "Dir[\"#{group}/**/*_test.rb\"].sort.each { |f| require File.expand_path(f) }"
        filter = keys.empty? ? "" : " -n '/\\A(#{keys.map { |k| Regexp.escape(k) }.join("|")})\\z/'"
        "#{bundle}ruby -Itest -e '#{load}' -- --seed #{seed}#{filter}"
      end
    end
  end
end
