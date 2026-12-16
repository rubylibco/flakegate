# typed: strict
# frozen_string_literal: true

module Flakegate
  # Diagnose names the likely cause of a flaky test from how it failed.
  #
  # The categories follow the root causes most often found in studies of flaky
  # tests (Luo et al., "An Empirical Analysis of Flaky Tests", FSE 2014): async
  # wait, concurrency, and test order dependence, plus network and resource
  # problems. The evidence is what flakegate already collects: the words in the
  # failure output (Pinto et al., "What is the Vocabulary of Flaky Tests?", MSR
  # 2020), and which run conditions it fails under.
  module Diagnose
    # Diagnosis is a likely cause and the evidence for it.
    class Diagnosis < T::Struct
      extend T::Sig

      const :cause, String # short name, e.g. "async wait"
      const :advice, String # what to look at
      const :evidence, T::Array[String] # why flakegate thinks so

      sig { returns(String) }
      def to_s = evidence.empty? ? cause : "#{cause}: #{evidence.join("; ")}"
    end

    TIMEOUT_WORDS = T.let(
      /time(d)?[ -]?out|deadline exceeded|execution expired|did not (finish|complete|return)|within \d+ ?(ns|µs|us|ms|s|m)\b|took too long|waited|unable to find (css|xpath|visible|field|button|link)/i,
      Regexp
    )
    # EXHAUSTED_WORDS are errors from the machine running out of local ports or
    # file handles. Many fast reruns of tests that open connections can cause
    # this themselves: closed TCP connections hold their port for a while.
    EXHAUSTED_WORDS = T.let(
      /can'?t assign requested address|cannot assign requested address|EADDRNOTAVAIL|too many open files|EMFILE|no buffer space available|ENOBUFS/i,
      Regexp
    )
    NETWORK_WORDS = T.let(
      /connection refused|address already in use|no such host|connection reset|broken pipe|network is unreachable|getaddrinfo|ECONNREFUSED|EADDRINUSE/i,
      Regexp
    )
    ORDER_WORDS = T.let(
      /already exists|has already been taken|duplicate|RecordNotUnique|not found|couldn't find|unexpected count|expected \d+ (rows|items|entries|records)/i,
      Regexp
    )

    class << self
      extend T::Sig

      # explain returns the likely cause of r's failures, or nil if r never failed.
      sig { params(r: Runner::Result).returns(T.nilable(Diagnosis)) }
      def explain(r)
        return nil if r.fails.zero?

        text = Array(r.first_failure).join("\n")
        with_file_only, alone_only, worse_under_stress, worse_in_other_zone, worse_under_chaos, worse_unordered, worse_paired, worse_traveled,
          worse_cold = compare(r.tallies)
        cond = [worse_cold, with_file_only, alone_only, worse_under_stress, worse_in_other_zone, worse_under_chaos, worse_unordered, worse_paired,
                worse_traveled].compact # what the run conditions show
        leaked = nil
        if r.leaked.positive?
          leaked = "it leaves threads running after it ends (#{r.leaked} after #{r.leak_runs} runs)"
          cond << leaked
        end

        if (m = EXHAUSTED_WORDS.match(text))
          Diagnosis.new(
            cause: "out of ports or file handles",
            advice: "the machine ran out of local ports or file handles, which many fast reruns can cause by themselves; " \
                    "rerun it with the test framework alone to see if it still fails, and check that the test closes its connections and files",
            evidence: ["the failure mentions #{quote(T.must(m[0]))}", *cond]
          )
        elsif (m = NETWORK_WORDS.match(text))
          Diagnosis.new(
            cause: "network or port",
            advice: "use a port chosen by the OS (0) or an in-process fake instead of a fixed port or a real service",
            evidence: ["the failure mentions #{quote(T.must(m[0]))}", *cond]
          )
        elsif (m = TIMEOUT_WORDS.match(text))
          Diagnosis.new(
            cause: "async wait",
            advice: "the test waits a fixed time for work done elsewhere; wait for a signal (Queue, ConditionVariable, Thread#join) or poll with a longer deadline",
            evidence: ["the failure is a timeout (#{quote(T.must(m[0]))})", *cond]
          )
        elsif worse_cold
          # Before the failure's words: a count off by one reads like test order, and it is not.
          Diagnosis.new(
            cause: "first use in a process",
            advice: "it fails when it is the first test to run in a new process, and passes once another test ran there: something it " \
                    "uses is set up lazily on first use, inside what it measures or expects (a database connection and its first " \
                    "BEGIN or schema query, often a second database's; a cache filled, a class loaded, a constant memoized); " \
                    "set it up in the test's own setup or a before(:suite) hook, or leave first use out of what it counts. " \
                    "CI's random order and sharding put it first now and then",
            evidence: cond
          )
        elsif (replayed = r.seed_replay) && replayed[2].positive? && replayed[1] == replayed[2]
          seed, = replayed
          Diagnosis.new(
            cause: "randomness",
            advice: "the test's random data decides whether it passes: look for rand, shuffle, sample, SecureRandom, Faker or factories " \
                    "with random values, and fix the data or handle the value that fails; replay it with " \
                    "flakegate -test '#{r.location}' -count 3 -seed #{seed}",
            evidence: ["it fails every time it reruns with seed #{seed} (#{replayed[1]}/#{replayed[2]}), " \
                       "and in #{Format.percent(r.fail_rate)} of runs with other seeds", *cond]
          )
        elsif worse_in_other_zone || worse_traveled
          Diagnosis.new(
            cause: "time zone or date",
            advice: "the test depends on the date or time it runs at: it mixes the local date (Date.today, Time.now) with UTC or the " \
                    "app's zone (Time.zone.today, Date.current), or computes tomorrow, next month or a minute from now, which crosses " \
                    "into another day, month or year at some moments; use one zone throughout, and freeze the time (travel_to) in the test",
            evidence: cond
          )
        elsif worse_paired
          Diagnosis.new(
            cause: "shared resource",
            advice: "two copies running at once, as parallel CI processes do, collide on something they share: a fixed port, file path, " \
                    "Redis key, search index or database rows; give each process its own (port 0, Dir.mktmpdir, TEST_ENV_NUMBER in names)",
            evidence: cond
          )
        elsif worse_unordered
          Diagnosis.new(
            cause: "unordered results",
            advice: "the test assumes an order nothing promises: a query with no ORDER BY (and find_by or take when several rows match), " \
                    "or Dir.children and Dir.entries; add an order to the query, or compare without order (match_array, sort)",
            evidence: cond
          )
        elsif worse_under_chaos
          Diagnosis.new(
            cause: "thread scheduling",
            advice: "it fails when threads run in another order or later than usual: look for data threads share without a Mutex, " \
                    "and for waits of a fixed time (sleep, join with a timeout) for work on another thread; synchronize the shared data, " \
                    "and wait for a signal (Thread#join, Queue#pop, ConditionVariable) instead",
            evidence: cond
          )
        elsif with_file_only || alone_only
          Diagnosis.new(
            cause: "test order",
            advice: "the result depends on which tests ran before it in the same process; look for globals, class-level state, " \
                    "caches, stubs or database rows one test leaves behind, and reset them in setup or teardown",
            evidence: cond
          )
        elsif worse_under_stress
          Diagnosis.new(
            cause: "timing",
            advice: "the test is sensitive to how fast the machine is; look for sleeps, timers, threads and fixed deadlines",
            evidence: cond
          )
        elsif (m = ORDER_WORDS.match(text))
          # What the failure says outranks a leak: a test can leak a thread and
          # still fail for another reason, so the leak stays as evidence.
          Diagnosis.new(
            cause: "shared state or test order",
            advice: "the test may depend on state left by another test; reset shared state in setup or teardown (before or after)",
            evidence: ["the failure mentions #{quote(T.must(m[0]))}", *cond]
          )
        elsif leaked
          Diagnosis.new(
            cause: "leaked thread",
            advice: "a thread from this run or an earlier one is still running and can interfere; stop every thread the test starts before it returns",
            evidence: cond
          )
        else
          Diagnosis.new(
            cause: "unknown",
            advice: "no known pattern matched; look for randomness, the current time, hash or thread ordering, or shared state",
            evidence: ["no run condition stands out"]
          )
        end
      end

      # worse reports whether a fails clearly more often than b: at least twice
      # the rate, and so much more that if b really failed as often as a, seeing
      # b's few failures would have a chance under 5% (a one-sided binomial test).
      sig { params(a: Count, b: Count).returns(T::Boolean) }
      def worse(a, b)
        return false if a.fails < 2 || b.runs.zero? || a.rate < 2 * b.rate

        binom_cdf(b.fails, b.runs, a.rate) < 0.05
      end

      private

      # compare looks for failures concentrated in some conditions: only with the
      # rest of the file, only alone, more under CPU stress, or more when the
      # local date differs from UTC's, or more under chaos or with unordered results shuffled. Where Go's
      # flakegate compares one CPU with several, this compares alone with the
      # whole file: Ruby has no GOMAXPROCS, and test order is the commoner cause.
      sig do
        params(tallies: T::Array[Runner::Tally])
          .returns([T.nilable(String), T.nilable(String), T.nilable(String), T.nilable(String), T.nilable(String), T.nilable(String),
                    T.nilable(String), T.nilable(String), T.nilable(String)])
      end
      def compare(tallies)
        alone = Count.new
        with_file = Count.new
        calm = Count.new
        stressed = Count.new
        other_zone = Count.new
        chaos = Count.new
        unordered = Count.new
        paired = Count.new
        traveled = Count.new
        cold = Count.new
        tallies.each do |t|
          if t.condition.cold # compared with warm runs alone
            cold.add(t)
            next
          end
          if t.condition.travel
            traveled.add(t)
            next
          end
          if t.condition.pair
            paired.add(t)
            next
          end
          if t.condition.chaos # likewise
            chaos.add(t)
            next
          end
          if t.condition.unordered
            unordered.add(t)
            next
          end
          if t.condition.tz # compared only with the calm runs in the machine's own zone
            other_zone.add(t)
            next
          end
          (t.condition.stress ? stressed : calm).add(t)
          next if t.condition.stress # compare scopes without stress, so a timing failure is not taken for test order

          (t.condition.scope == Runner::Scope::Alone ? alone : with_file).add(t)
        end
        with_file_only = if alone.fails.zero? && worse(with_file, alone)
                           "fails only with the rest of its file (#{with_file.fails}/#{with_file.runs}) and never alone (0/#{alone.runs})"
                         end
        alone_only = if with_file.fails.zero? && worse(alone, with_file)
                       "fails only alone (#{alone.fails}/#{alone.runs}) and never with the rest of its file (0/#{with_file.runs})"
                     end
        worse_under_stress = if worse(stressed, calm)
                               "fails more while the CPUs are busy (#{stressed.fails}/#{stressed.runs} vs #{calm.fails}/#{calm.runs})"
                             end
        worse_in_other_zone = if worse(other_zone, calm)
                                "fails more when today's date differs from UTC's (#{other_zone.fails}/#{other_zone.runs} vs #{calm.fails}/#{calm.runs})"
                              end
        worse_under_chaos = if worse(chaos, calm)
                              "fails more with threads switched and delayed at random (#{chaos.fails}/#{chaos.runs} vs #{calm.fails}/#{calm.runs})"
                            end
        worse_unordered = if worse(unordered, calm)
                            "fails more with unordered results shuffled (#{unordered.fails}/#{unordered.runs} vs #{calm.fails}/#{calm.runs})"
                          end
        worse_paired = if worse(paired, calm)
                         "fails more when two copies run at once (#{paired.fails}/#{paired.runs} vs #{calm.fails}/#{calm.runs})"
                       end
        worse_traveled = if worse(traveled, calm)
                           "fails more with the clock at the end of a day, month or year (#{traveled.fails}/#{traveled.runs} vs #{calm.fails}/#{calm.runs})"
                         end
        worse_cold = if worse(cold, alone)
                       "fails when it runs first in a new process (#{cold.fails}/#{cold.runs}) and seldom once warm (#{alone.fails}/#{alone.runs} alone)"
                     end
        [with_file_only, alone_only, worse_under_stress, worse_in_other_zone, worse_under_chaos, worse_unordered, worse_paired, worse_traveled,
         worse_cold]
      end

      # binom_cdf is the chance of k or fewer successes in n trials with success chance p.
      sig { params(k: Integer, n: Integer, p: Float).returns(Float) }
      def binom_cdf(k, n, p)
        return k >= n ? 1.0 : 0.0 if p >= 1

        (0..k).sum do |i|
          lc = lgamma(n + 1)
          li = lgamma(i + 1)
          lr = lgamma(n - i + 1)
          Math.exp(lc - li - lr + (i * Math.log(p)) + ((n - i) * Math.log(1 - p)))
        end.to_f
      end

      sig { params(x: Integer).returns(Float) }
      def lgamma(x) = T.cast(Math.lgamma(x), [Float, Integer]).first

      sig { params(s: String).returns(String) }
      def quote(s) = "\"#{s.strip}\""
    end

    # Count sums runs across conditions.
    class Count
      extend T::Sig

      sig { returns(Integer) }
      attr_reader :passes, :fails

      sig { params(passes: Integer, fails: Integer).void }
      def initialize(passes: 0, fails: 0)
        @passes = T.let(passes, Integer)
        @fails = T.let(fails, Integer)
      end

      sig { params(t: Runner::Tally).void }
      def add(t)
        @passes += t.passes
        @fails += t.fails
      end

      sig { returns(Integer) }
      def runs = passes + fails

      sig { returns(Float) }
      def rate = fails.to_f / [runs, 1].max
    end
  end
end
