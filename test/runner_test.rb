# typed: true
# frozen_string_literal: true

require "test_helper"
require "tmpdir"

class RunnerTest < Minitest::Test
  include Flakegate

  FLAKY = "#{FIXTURES}/flaky/flaky_test.rb".freeze
  FLAKY_SPEC = "#{FIXTURES}/flaky/flaky_spec.rb".freeze
  CRASH = "#{FIXTURES}/crash/crash_test.rb".freeze
  LEAKY = "#{FIXTURES}/leaky/leaky_test.rb".freeze
  STATE = "#{FIXTURES}/state/state_test.rb".freeze
  STATE_SPEC = "#{FIXTURES}/state/state_spec.rb".freeze

  def run_opts(file:, tests:, count:, condition: Runner::Condition.new)
    Runner::Options.new(dir: ROOT, file: file, tests: tests, count: count, condition: condition)
  end

  def test_run_finds_flaky_test
    # test_foo fails ~1 in 6, so 100 clean runs is about 1 in 80 million.
    foo, stable = Runner.run(run_opts(file: FLAKY, tests: %w[test_foo test_stable], count: 100))
    foo = T.must(foo)
    stable = T.must(stable)
    assert_equal [100, 100], [foo.runs, stable.runs]
    assert_equal "flaky", foo.status, "test_foo: #{foo.fails}/#{foo.runs} failed"
    assert_equal "stable", stable.status
    assert_equal "FlakyTest#test_foo", foo.name
  end

  def test_run_finds_flaky_rspec_example
    # "waits for a worker" (line 7) fails ~1 in 6, like test_foo.
    ex, = Runner.run(run_opts(file: FLAKY_SPEC, tests: ["7"], count: 100))
    ex = T.must(ex)
    assert_equal "flaky", ex.status, "#{ex.fails}/#{ex.runs} failed"
    assert_equal "Flaky waits for a worker", ex.name
    assert_match "worker did not finish within 10ms", Array(ex.first_failure).join("\n")
  end

  def test_run_unknown_test
    err = assert_raises(Runner::Error) { Runner.run(run_opts(file: FLAKY, tests: ["test_does_not_exist"], count: 1)) }
    assert_match "test_does_not_exist", err.message
  end

  # A test that skips itself was found, so it is reported as skipped, not as missing.
  def test_run_skipped_test
    skip_r, stable = Runner.run(run_opts(file: FLAKY, tests: %w[test_skip test_stable], count: 3))
    skip_r = T.must(skip_r)
    stable = T.must(stable)
    assert_equal ["skipped", 3, 0], [skip_r.status, skip_r.skips, skip_r.runs]
    assert_equal ["stable", 3], [stable.status, stable.runs]
  end

  # Run with the rest of its file, an order-dependent test fails; alone, it never does.
  def test_run_scopes_expose_test_order
    [FLAKY, FLAKY_SPEC].zip(["OrderTest#test_reads_empty", "27"]).each do |file, test|
      alone, = Runner.run(run_opts(file: file, tests: [test], count: 30))
      with_file, = Runner.run(run_opts(file: file, tests: [test], count: 30,
                                       condition: Runner::Condition.new(scope: Runner::Scope::WithFile)))
      assert_equal "stable", T.must(alone).status, "#{file} #{test} alone"
      assert_operator T.must(with_file).fails, :>, 0, "#{file} #{test} with its file"
      assert_match(/--seed \d+/, T.must(with_file).repro)
    end
  end

  # A line that makes several tests in a loop names them all; a line that
  # spans tests on different lines, like a describe, names none.
  def test_run_line_with_tests_made_in_a_loop
    [[FLAKY, "44", "LoopTest#test_kind_a and 2 more defined on line 44"],
     [FLAKY_SPEC, "36", "Loop handles a and 2 more on line 36"]].each do |file, line, name|
      r, = Runner.run(run_opts(file: file, tests: [line], count: 4))
      r = T.must(r)
      assert_equal [name, 12, "stable"], [r.name, r.runs, r.status], file
    end
    err = assert_raises(Runner::Error) { Runner.run(run_opts(file: FLAKY_SPEC, tests: ["5"], count: 1)) }
    assert_match(/names \d+ examples/, err.message)
  end

  # Files a test leaves open, about one per run, are reported; one it closes is not.
  def test_run_reports_files_left_open
    opens, reads = %w[test_opens_file test_reads_file].map do |t|
      T.must(Runner.run(Runner::Options.new(dir: ROOT, file: LEAKY, tests: [t], count: 5, leaks: true)).first)
    end
    opens = T.must(opens)
    assert_equal [4, 4, "test/fixtures/leaky/leaky_test.rb"], [opens.files_left, opens.files_runs, opens.file_left]
    assert_equal 0, T.must(reads).files_left
  end

  # Shared state a test leaves changed is reported; state set on first use,
  # as a cache is, or changed and put back, is not.
  def test_run_reports_state_left_changed
    want = {
      "test_sets_env" => ['ENV["FLAKEGATE_FIXTURE_FLAG"] was set'],
      "test_sets_class_variable" => ["StateSettings.@@tax changed from 0.2 to 0.25"],
      "test_sets_class_instance_variable" => ["StateSettings.@mode changed from :normal to :fast"],
      "test_fills_constant" => ["StateSettings::PRICES changed from Hash of 0 to Hash of 1"],
      "test_sets_global" => ["$state_flag changed from false to true"],
      "test_freezes_time" => ["Time.now changed from the real time to frozen"],
      "test_memoizes" => [],
      "test_warms_up" => [],
      "test_restores" => [],
    }
    want.each do |test, changes|
      r = T.must(Runner.run(Runner::Options.new(dir: ROOT, file: STATE, tests: [test], count: 3, state: true)).first)
      assert_equal [changes, "stable", 3], [r.state_left, r.status, r.runs], test
    end
    [["8", ['ENV["FLAKEGATE_FIXTURE_SPEC"] was set']], ["12", []]].each do |line, changes|
      r = T.must(Runner.run(Runner::Options.new(dir: ROOT, file: STATE_SPEC, tests: [line], count: 3, state: true)).first)
      assert_equal changes, r.state_left, "#{STATE_SPEC}:#{line}"
    end
    # The order fixtures' polluter fills a top-level constant.
    r = T.must(Runner.run(Runner::Options.new(dir: ROOT, file: "#{FIXTURES}/order/polluter_test.rb", tests: ["test_polluter"],
                                              count: 2, state: true)).first)
    assert_equal ["OrderCache changed from Hash of 0 to Hash of 1"], r.state_left
    # Without state: true, or run with its file, it is not checked.
    off = T.must(Runner.run(Runner::Options.new(dir: ROOT, file: STATE, tests: ["test_sets_env"], count: 2)).first)
    file = T.must(Runner.run(Runner::Options.new(dir: ROOT, file: STATE, tests: ["test_sets_env"], count: 2, state: true,
                                                 condition: Runner::Condition.new(scope: Runner::Scope::WithFile))).first)
    assert_equal [[], []], [off.state_left, file.state_left]
  end

  # Traced, a flaky test's failing runs show the branch they take.
  def test_run_traces_where_failing_runs_differ
    r = T.must(Runner.run(Runner::Options.new(dir: ROOT, file: "#{FIXTURES}/branchy/branchy_test.rb", tests: ["test_branchy"],
                                                    count: 60, trace: true)).first)
    assert_equal "flaky", r.status, "#{r.fails}/#{r.runs} failed"
    assert_equal 2, r.suspects.size, r.suspects.join("\n")
    assert_match %r{\Atest/fixtures/branchy/branchy_test.rb:16 runs only when it fails \(in (\d+) of \1 failing runs, 0 of \d+ passing\)\z},
                 r.suspects[0]
    assert_match %r{\Atest/fixtures/branchy/branchy_test.rb:18 runs only when it passes }, r.suspects[1]
  end

  def test_suspects
    lines = [
      ["app/a.rb", 10, 4, 0], ["app/a.rb", 11, 4, 0], ["app/a.rb", 12, 4, 1], # a range, then a line that runs once when passing
      ["app/b.rb", 5, 0, 20], # runs only when it passes
      ["app/c.rb", 7, 1, 10], # tells little
    ]
    want = [
      "app/a.rb:10-11 runs only when it fails (in 4 of 4 failing runs, 0 of 20 passing)",
      "app/a.rb:12 runs mostly when it fails (in 4 of 4 failing runs, 1 of 20 passing)",
      "app/b.rb:5 runs only when it passes (in 0 of 4 failing runs, 20 of 20 passing)",
    ]
    assert_equal want, Runner.suspects(4, 20, lines)
    assert_empty Runner.suspects(1, 20, lines) # one failure is not enough to compare
  end

  # Under chaos a race on a counter shows; alone it does not, and a
  # synchronized counter passes under both.
  def test_run_chaos_condition_exposes_races
    file = "#{FIXTURES}/chaos/race_test.rb"
    chaos = Runner::Condition.new(chaos: true)
    calm, = Runner.run(run_opts(file: file, tests: ["test_counter_race"], count: 30))
    raced, = Runner.run(run_opts(file: file, tests: ["test_counter_race"], count: 30, condition: chaos))
    locked, = Runner.run(run_opts(file: file, tests: ["test_locked_counter"], count: 30, condition: chaos))
    assert_equal "stable", T.must(calm).status
    assert_operator T.must(raced).fails, :>, 0, "a race under chaos"
    assert_match(/-condition alone,chaos/, T.must(raced).repro)
    assert_equal "stable", T.must(locked).status
  end

  # With unordered results shuffled, a test that assumes Dir.children's
  # order fails; one that sorts does not.
  def test_run_unordered_condition
    file = "#{FIXTURES}/unordered/listing_test.rb"
    shuffled = Runner::Condition.new(unordered: true)
    assumes, = Runner.run(run_opts(file: file, tests: ["test_first_entry"], count: 20, condition: shuffled))
    sorted, = Runner.run(run_opts(file: file, tests: ["test_sorted"], count: 20, condition: shuffled))
    assert_operator T.must(assumes).fails, :>, 0
    assert_equal "stable", T.must(sorted).status, Array(T.must(sorted).first_failure).join("\n")
  end

  # In a project with ActiveRecord, queries with no ORDER BY come back
  # shuffled, find_by included; ordered and DISTINCT queries are left alone.
  # Needs test/fixtures/ar's own bundle: `bundle install` there.
  def test_run_unordered_active_record
    dir = File.join(ROOT, FIXTURES, "ar")
    installed = Bundler.with_unbundled_env { system("bundle", "check", chdir: dir, out: File::NULL, err: File::NULL) }
    flunk "#{dir}'s bundle is not installed" if !installed && ENV["FLAKEGATE_AR"] # CI installs it
    skip "bundle install in #{dir} to run it" unless installed

    got = Bundler.with_unbundled_env do
      %w[test_find_by_assumes_order test_to_a_assumes_order test_ordered test_distinct_is_left_alone].to_h do |t|
        r = Runner.run(Runner::Options.new(dir: dir, file: "test/items_test.rb", tests: [t], count: 12,
                                           condition: Runner::Condition.new(unordered: true))).first
        [t, T.must(r).fails.positive?]
      end
    end
    want = { "test_find_by_assumes_order" => true, "test_to_a_assumes_order" => true, "test_ordered" => false, "test_distinct_is_left_alone" => false }
    assert_equal want, got
  end

  # Two copies at once collide on a fixed port; with a port the OS picks they
  # do not, and each copy's runs count.
  def test_run_pair_condition
    file = "#{FIXTURES}/shared/shared_test.rb"
    pair = Runner::Condition.new(pair: true)
    fixed, = Runner.run(run_opts(file: file, tests: ["test_fixed_port"], count: 15, condition: pair))
    any, = Runner.run(run_opts(file: file, tests: ["test_any_port"], count: 15, condition: pair))
    alone, = Runner.run(run_opts(file: file, tests: ["test_fixed_port"], count: 15))
    assert_operator T.must(fixed).fails, :>, 0, "fixed port, two copies"
    assert_match(/EADDRINUSE|Address already in use/, Array(T.must(fixed).first_failure).join)
    assert_equal ["stable", 30], [T.must(any).status, T.must(any).runs]
    assert_equal "stable", T.must(alone).status
  end

  # The second copy gets the next TEST_ENV_NUMBER, as parallel_tests gives
  # its second process: a file named by it is not shared, a fixed one is.
  def test_run_pair_condition_gives_copies_their_own_env_number
    assert_equal({}, Runner::Workers.copy_env(0, {}))
    assert_equal({ "TEST_ENV_NUMBER" => "2" }, Runner::Workers.copy_env(1, {}))
    assert_equal({ "TEST_ENV_NUMBER" => "2" }, Runner::Workers.copy_env(1, { "TEST_ENV_NUMBER" => "" }))
    assert_equal({ "TEST_ENV_NUMBER" => "4" }, Runner::Workers.copy_env(1, { "TEST_ENV_NUMBER" => "3" }))

    file = "#{FIXTURES}/shared/shared_test.rb"
    pair = Runner::Condition.new(pair: true)
    fixed, = Runner.run(run_opts(file: file, tests: ["test_fixed_file"], count: 15, condition: pair))
    own, = Runner.run(run_opts(file: file, tests: ["test_env_file"], count: 15, condition: pair))
    assert_operator T.must(fixed).fails, :>, 0, "a fixed file name, two copies"
    assert_equal ["stable", 30], [T.must(own).status, T.must(own).runs]
  end

  # Without a database for the second copy, pair is noted as not run, not
  # reported as a shared resource, and the test's other runs still count.
  def test_run_budget_notes_pair_without_second_database
    workers = Runner::Workers.new
    target = Runner::Target.new(dir: ROOT, file: "#{FIXTURES}/shared/shared_test.rb", test: "test_needs_database")
    results, = Runner.run_budget([target], Runner::Budget.new(total: 3.0, max_runs: 60, workers: workers,
                                                                conditions: [Runner::Condition.new, Runner::Condition.new(pair: true)]))
    r = T.must(results.first)
    assert_equal ["stable", 0], [r.status, r.fails]
    assert_operator r.runs, :>, 0
    assert(r.notes.any? { |n| n.start_with?("pair: not run") && n.include?("TEST_ENV_NUMBER=2") }, r.notes.inspect)
    assert workers.unavailable(ROOT)
  ensure
    workers&.close
  end

  # Connections beyond this machine are reported; local ones are not.
  def test_run_reports_network
    file = "#{FIXTURES}/shared/shared_test.rb"
    out, local = %w[test_connects_out test_connects_local].map do |t|
      T.must(Runner.run(Runner::Options.new(dir: ROOT, file: file, tests: [t], count: 2, network: true)).first)
    end
    assert_equal ["example.com:80"], T.must(out).network
    assert_empty T.must(local).network
  end

  def test_travel_moments
    got = Runner.travel_moments(Time.new(2026, 4, 10, 9, 0, 0)).map { |f| Time.at(f).strftime("%F %T") }
    assert_equal ["2026-04-10 23:59:30", "2026-04-30 12:00:00", "2026-05-31 12:00:00", "2026-12-31 23:59:30"], got
    # On a 31st that a shorter month follows, that day is the next 31st.
    assert_equal "2026-03-31 12:00:00", Time.at(T.must(Runner.travel_moments(Time.new(2026, 3, 31, 8))[2])).strftime("%F %T")
  end

  # With the clock moved to the end of the day, a test that adds a minute to
  # now fails; one that fixes its date does not.
  def test_run_travel_condition
    file = "#{FIXTURES}/clock/clock_test.rb"
    travel = Runner::Condition.new(travel: true)
    minute, = Runner.run(run_opts(file: file, tests: ["test_minute_later_is_today"], count: 8, condition: travel))
    fixed, = Runner.run(run_opts(file: file, tests: ["test_frozen_date"], count: 8, condition: travel))
    assert_operator T.must(minute).fails, :>=, 2, "the end of the day and of the year come round twice in 8 runs"
    assert_equal "stable", T.must(fixed).status
  end

  # A failure that replays with its seed is the seed's doing.
  def test_run_budget_replays_failing_seed
    workers = Runner::Workers.new
    results, = Runner.run_budget([Runner::Target.new(dir: ROOT, file: "#{FIXTURES}/clock/clock_test.rb", test: "test_random_zero")],
                                 Runner::Budget.new(total: 3.0, max_runs: 200, conditions: [Runner::Condition.new], workers: workers))
    r = T.must(results.first)
    assert_equal "flaky", r.status
    seed, fails, runs = r.seed_replay
    assert_equal [Runner::REPLAY_RUNS, Runner::REPLAY_RUNS], [fails, runs]
    assert_equal r.fail_seeds["alone"], seed
    d = T.must(Diagnose.explain(r))
    assert_equal "randomness", d.cause
    assert_match(/-count 3 -seed #{seed}/, d.advice)
  ensure
    workers&.close
  end

  def test_parallel_project
    Dir.mktmpdir do |dir|
      refute Runner.parallel_project?(dir)
      File.write(File.join(dir, "Gemfile.lock"), "GEM\n  specs:\n    parallel_tests (4.7.1)\n")
      assert Runner.parallel_project?(dir)
      File.write(File.join(dir, "Gemfile.lock"), "GEM\n  specs:\n    rails (8.0.0)\n")
      FileUtils.mkdir_p(File.join(dir, "test"))
      File.write(File.join(dir, "test/test_helper.rb"), "class ActiveSupport::TestCase\n  parallelize(workers: :number_of_processors)\nend\n")
      assert Runner.parallel_project?(dir)
    end
  end

  # A probe condition stops at PROBE_RUNS, and its time goes to the others.
  def test_run_budget_caps_probe_conditions
    conds = [Runner::Condition.new, Runner::Condition.new(unordered: true)]
    workers = Runner::Workers.new
    results, = Runner.run_budget([Runner::Target.new(dir: ROOT, file: "#{FIXTURES}/slow/slow_test.rb", test: "test_a")],
                                 Runner::Budget.new(total: 2.0, max_runs: 1000, conditions: conds, workers: workers))
    calm, probe = T.must(results.first).tallies.map { |t| t.passes + t.fails }
    assert_equal Runner::PROBE_RUNS, probe
    assert_operator T.must(calm), :>, 2 * Runner::PROBE_RUNS
  ensure
    workers&.close
  end

  # Warm, a test that fails only when it runs first in its process fails at
  # most once per process; cold, every run is first, so it fails every
  # time, and the diagnosis says so.
  def test_cold_condition_exposes_first_use
    file = "#{FIXTURES}/cold/cold_test.rb"
    cold = T.must(Runner.run(Runner::Options.new(dir: ROOT, file: file, tests: ["test_counts_one_query"], count: 3,
                                                 condition: Runner::Condition.new(cold: true), state: true, leaks: true)).first)
    assert_equal [3, 0], [cold.fails, cold.passes]
    assert_empty cold.state_left # nothing is checked around a cold run
    assert_equal "bundle exec ruby -Itest #{file} --name '/test_counts_one_query\\z/'", cold.repro

    workers = Runner::Workers.new
    results, = Runner.run_budget([Runner::Target.new(dir: ROOT, file: file, test: "test_counts_one_query")],
                                 Runner::Budget.new(total: 4.0, max_runs: 200, workers: workers,
                                                    conditions: [Runner::Condition.new, Runner::Condition.new(cold: true)]))
    r = T.must(results.first)
    warm, cold_tally = r.tallies.map { |t| [t.fails, t.passes + t.fails] }
    assert_equal [Runner::COLD_RUNS, Runner::COLD_RUNS], cold_tally
    assert_operator T.must(warm)[1], :>, 10
    assert_operator T.must(warm)[0], :<=, 1 # its process's first run
    d = T.must(Diagnose.explain(r))
    assert_equal "first use in a process", d.cause
    assert_match "fails when it runs first in a new process (3/3)", d.to_s
  ensure
    workers&.close
  end

  # A condition too slow for what is left of a share is stopped, and the
  # time goes to the conditions that still fit, instead of ending the test.
  def test_run_budget_drops_a_condition_too_slow_for_its_share
    conds = [Runner::Condition.new, Runner::Condition.new(scope: Runner::Scope::WithFile)]
    workers = Runner::Workers.new
    start = Runner.now
    results, = Runner.run_budget([Runner::Target.new(dir: ROOT, file: "#{FIXTURES}/slow/slow_file_test.rb", test: "test_fast")],
                                 Runner::Budget.new(total: 3.0, max_runs: 1000, conditions: conds, workers: workers))
    alone, with_file = T.must(results.first).tallies.map { |t| t.passes + t.fails }
    assert_operator T.must(alone), :>, 20
    assert_includes 1..2, with_file
    assert_operator Runner.now - start, :<, 6.0
  ensure
    workers&.close
  end

  # Once the budget is spent, the tests whose turn has not come are not
  # started, and are reported as not run rather than as stable.
  def test_run_budget_stops_at_the_deadline
    file = "#{FIXTURES}/slow/slow_file_test.rb"
    start = Runner.now
    results, stopped = Runner.run_budget([Runner::Target.new(dir: ROOT, file: file, test: "test_slow"),
                                          Runner::Target.new(dir: ROOT, file: file, test: "test_fast")],
                                         Runner::Budget.new(total: 0.5, max_runs: 1000))
    assert_nil stopped
    assert_equal [%w[test_slow stable], ["test_fast", "not run"]], results.map { |r| [r.test, r.status] }
    assert_match "budget ran out", Format.verdict(T.must(results.last))
    assert_operator Runner.now - start, :<, 4.0
    assert_operator T.must(results.first).wall, :>=, 1.2
  end

  # No worker outlives its file's turn: each holds a loaded app, and a run
  # over hundreds of files must not keep hundreds of them.
  def test_run_budget_ends_workers_after_their_file
    workers = Runner::Workers.new
    targets = [[FLAKY, "test_stable"], ["#{FIXTURES}/slow/slow_test.rb", "test_a"], ["#{FIXTURES}/slow/slow_file_test.rb", "test_fast"]]
              .map { |f, t| Runner::Target.new(dir: ROOT, file: f, test: t) }
    results, = Runner.run_budget(targets, Runner::Budget.new(total: 3.0, max_runs: 50, workers: workers,
                                                             conditions: [Runner::Condition.new, Runner::Condition.new(scope: Runner::Scope::WithFile)]))
    assert_equal %w[stable stable stable], results.map(&:status)
    assert_equal 0, workers.live
  ensure
    workers&.close
  end

  # Suite hooks run once per process, around all its runs, as in one
  # `rspec` process: not once per rerun.
  def test_rspec_suite_hooks_run_once_per_process
    Dir.mktmpdir do |tmp|
      log = File.join(tmp, "suite.log")
      ENV["FLAKEGATE_SUITE_LOG"] = log
      r = T.must(Runner.run(Runner::Options.new(dir: ROOT, file: "#{FIXTURES}/suite/suite_spec.rb", tests: ["17"], count: 20)).first)
      assert_equal ["stable", 20], [r.status, r.runs]
      assert_operator r.seconds, :<, 1.0 # 20 runs, not 20 times the hook's 0.1s
      assert_equal %w[before after], File.readlines(log, chomp: true)
    ensure
      ENV.delete("FLAKEGATE_SUITE_LOG")
    end
  end

  # A thread left running is reported with where it waits and who started
  # it; one that is still finishing, or that the test waits for, is not.
  def test_run_reports_leaked_threads
    # Threads are counted from a test's second run in its process, so a
    # thread a library starts on first use and keeps is not a leak.
    want = { "test_leaks" => 4, "test_finishes_late" => 0, "test_starts_pool" => 0, "test_uses_named_pool" => 0, "test_clean" => 0 }
    want.each do |test, leaked|
      r = T.must(Runner.run(Runner::Options.new(dir: ROOT, file: LEAKY, tests: [test], count: 5, leaks: true)).first)
      assert_equal [leaked, "stable"], [r.leaked, r.status], test
      next if leaked.zero?

      assert_equal 4, r.leak_runs
      leak = r.leak.join("\n")
      assert_match "is waiting", leak
      assert_match(/started by:\n.*leaky_test.rb:18:in .*start_worker/, leak)
    end
    # Without leaks: true, or run with its file, it is not checked.
    off = T.must(Runner.run(Runner::Options.new(dir: ROOT, file: LEAKY, tests: ["test_leaks"], count: 2)).first)
    file = T.must(Runner.run(Runner::Options.new(dir: ROOT, file: LEAKY, tests: ["test_leaks"], count: 2, leaks: true,
                                                 condition: Runner::Condition.new(scope: Runner::Scope::WithFile))).first)
    assert_equal [0, 0], [off.leaked, file.leaked]
  end

  # Under the tz condition the local date differs from UTC's, so a test that
  # mixes the two fails every run; in UTC it passes.
  def test_run_tz_condition_exposes_date_bugs
    file = "#{FIXTURES}/dates/dates_test.rb"
    tz_was = ENV.fetch("TZ", nil)
    ENV["TZ"] = "UTC"
    utc = T.must(Runner.run(run_opts(file: file, tests: ["test_today_is_utc"], count: 3)).first)
    other = T.must(Runner.run(run_opts(file: file, tests: ["test_today_is_utc"], count: 3,
                                       condition: Runner::Condition.new(tz: true))).first)
    assert_equal [3, 0], [utc.passes, utc.fails]
    assert_equal [0, 3], [other.passes, other.fails]
    assert_includes Array(other.first_failure).join("\n"), "the local date is not UTC's"
    assert_equal "flakegate -test '#{file}:test_today_is_utc' -count 3 -condition alone,tz", other.repro
  ensure
    ENV["TZ"] = tz_was
  end

  def test_other_date_zone
    [Time.utc(2026, 12, 7, 0, 30), Time.utc(2026, 12, 7, 11, 59), Time.utc(2026, 12, 7, 12, 0), Time.utc(2026, 12, 7, 23, 59)].each do |at|
      zone = Runner.other_date_zone(at)
      local = at.getlocal(zone == "Etc/GMT+12" ? "-12:00" : "+14:00")
      refute_equal [at.year, at.yday], [local.year, local.yday], "#{at}: #{zone}"
    end
  end

  # A worker lists a test it has listed before, as the base check lists a
  # test and then run_budget checks it again on the same worker.
  def test_missing_twice_on_one_worker
    workers = Runner::Workers.new
    2.times do |i|
      assert_empty Runner.missing(ROOT, FLAKY, ["test_stable"], workers: workers), "listing #{i + 1}"
    end
  ensure
    workers&.close
  end

  def test_split_location
    assert_equal ["spec/a_spec.rb", "12"], Runner.split_location("spec/a_spec.rb:12")
    assert_equal ["test/a_test.rb", "A::BTest#test_x"], Runner.split_location("test/a_test.rb:A::BTest#test_x")
    assert_equal ["spec/a_spec.rb", "[1:2]"], Runner.split_location("spec/a_spec.rb[1:2]")
    assert_nil Runner.split_location("test_x")
    assert_equal "spec/a_spec.rb[1:2]", Runner.location("spec/a_spec.rb", "[1:2]")
  end

  def test_condition_parse
    assert_equal Runner::Condition.new(scope: Runner::Scope::WithFile, stress: true), Runner::Condition.parse("file,stress")
    assert_equal "alone", Runner::Condition.parse("alone").to_s
    assert_equal Runner::Condition.new(tz: true), Runner::Condition.parse("alone,tz")
    assert_equal "alone,tz", Runner::Condition.new(tz: true).to_s
    assert_equal Runner::Condition.new(chaos: true), Runner::Condition.parse("alone,chaos")
    refute_equal Runner::Condition.new(chaos: true), Runner::Condition.new
    assert_equal Runner::Condition.new(unordered: true), Runner::Condition.parse("alone,unordered")
    assert_equal "alone,pair", Runner::Condition.parse("alone,pair").to_s
    assert Runner::Condition.parse("alone,travel").probe
    assert_equal Runner::Condition.new(cold: true), Runner::Condition.parse("alone,cold")
    assert_equal "alone,cold", Runner::Condition.new(cold: true).to_s
    assert_raises(ArgumentError) { Runner::Condition.parse("file,cold") }
    assert_equal [false, true, true], [Runner::Condition.new(chaos: true), Runner::Condition.new(tz: true),
                                       Runner::Condition.new(unordered: true)].map(&:probe)
    assert_raises(ArgumentError) { Runner::Condition.parse("cpu=4") }
  end

  def test_status
    {
      { passes: 5 } => "stable",
      { passes: 4, fails: 1 } => "flaky",
      { fails: 5 } => "failing",
      { skips: 5 } => "skipped",
      { passes: 3, skips: 2 } => "stable",
      { passes: 3, err: "boom" } => "error",
    }.each do |fields, want|
      assert_equal want, T.unsafe(Runner::Result).new(file: "a_test.rb", test: "test_a", **fields).status, fields.inspect
    end
  end

  def test_max_fail_rate
    got = Runner::Result.new(file: "a_test.rb", test: "test_a", passes: 200).max_fail_rate
    assert_in_delta 0.0149, got, 0.0001
  end

  def test_run_budget
    budget = 6.0
    conds = [Runner::Condition.new(scope: Runner::Scope::Alone), Runner::Condition.new(scope: Runner::Scope::WithFile)]
    start = Runner.now
    workers = Runner::Workers.new # as the command does, so a slow machine still gets many runs
    results, stopped = Runner.run_budget(
      [Runner::Target.new(dir: ROOT, file: FLAKY, test: "test_foo"),
       Runner::Target.new(dir: ROOT, file: FLAKY, test: "test_stable")],
      Runner::Budget.new(total: budget, max_runs: 500, conditions: conds, workers: workers)
    )
    assert_nil stopped
    assert_operator Runner.now - start, :<, 2 * budget
    foo = T.must(results[0])
    stable = T.must(results[1])
    assert_equal "flaky", foo.status, "test_foo: #{foo.fails}/#{foo.runs} failed"
    assert_equal conds, foo.tallies.map(&:condition)
    assert_match "worker did not finish within 10ms", Array(foo.first_failure).join("\n")
    refute_empty foo.repro
    # How many runs fit in the budget depends on the machine, so check only
    # that it ran, stayed stable and kept within the cap.
    assert_equal "stable", stable.status
    assert_includes 1..500, stable.runs
    assert_empty stable.repro
    assert_nil stable.first_failure
  ensure
    workers&.close
  end

  # A target's share of the budget follows its weight.
  def test_run_budget_weights_shares
    workers = Runner::Workers.new
    results, = Runner.run_budget(
      [Runner::Target.new(dir: ROOT, file: "#{FIXTURES}/slow/slow_test.rb", test: "test_a"),
       Runner::Target.new(dir: ROOT, file: "#{FIXTURES}/slow/slow_test.rb", test: "test_b", weight: 3.0)],
      Runner::Budget.new(total: 3.0, max_runs: 100_000, workers: workers)
    )
    light, heavy = results.map(&:runs)
    assert_operator T.must(heavy), :>, 2 * T.must(light), "runs: #{light} vs #{heavy}"
  ensure
    workers&.close
  end

  # Lanes run test files at once, so a budget fits more runs; a file's
  # targets stay in one lane, and the results keep the targets' order.
  def test_run_budget_parallel
    slow = "#{FIXTURES}/slow/slow_test.rb"
    targets = [Runner::Target.new(dir: ROOT, file: slow, test: "test_a"), Runner::Target.new(dir: ROOT, file: FLAKY, test: "test_stable"),
               Runner::Target.new(dir: ROOT, file: slow, test: "test_b")]
    runs = [1, 2].map do |lanes|
      workers = Runner::Workers.new
      results, stopped = Runner.run_budget(targets, Runner::Budget.new(total: 2.0, max_runs: 2000, workers: workers, parallel: lanes))
      assert_nil stopped
      assert_equal targets.map(&:test), results.map(&:test)
      results.select { |r| r.file == slow }.sum(&:runs)
    ensure
      workers&.close
    end
    assert_operator T.must(runs[1]), :>, 1.3 * T.must(runs[0]), "runs of the slow file with 1 and 2 lanes: #{runs}"
  end

  # One holder alone, or many together: a stress round waits for calm ones.
  def test_gate
    gate = Runner::Gate.new
    log = Queue.new
    calm = Array.new(2) { |i| Thread.new { gate.shared { log << [:calm, i, :in]; sleep 0.05; log << [:calm, i, :out] } } }
    sleep 0.01
    alone = Thread.new { gate.alone { log << [:stress, :in]; log << [:stress, :out] } }
    [*calm, alone].each(&:join)
    events = Array.new(log.size) { log.pop }
    stress_in = events.index([:stress, :in])
    assert_equal 4, events.first(T.must(stress_in)).size, "both calm rounds end before stress starts: #{events}"
  end

  # Workers keep each test process for later rounds: one per test alone, and
  # one for the whole file, which also lists the tests.
  def test_run_budget_reuses_processes
    workers = Runner::Workers.new
    conds = [Runner::Condition.new(scope: Runner::Scope::Alone), Runner::Condition.new(scope: Runner::Scope::WithFile)]
    results, = Runner.run_budget(
      [Runner::Target.new(dir: ROOT, file: FLAKY, test: "test_stable"),
       Runner::Target.new(dir: ROOT, file: FLAKY, test: "OrderTest#test_reads_empty")],
      Runner::Budget.new(total: 4.0, max_runs: 200, conditions: conds, workers: workers)
    )
    stable = T.must(results[0])
    assert_equal ["stable", conds], [stable.status, stable.tallies.map(&:condition)]
    assert_equal 3, workers.started
  ensure
    workers&.close
  end

  # Preloaded, workers are forked from one process that loaded the helpers,
  # and run as a new process would.
  def test_preloaded_workers
    workers = Runner::Workers.new(preload: true)
    r, = Runner.run(Runner::Options.new(dir: ROOT, file: FLAKY, tests: ["test_stable"], count: 3, workers: workers))
    s, = Runner.run(Runner::Options.new(dir: ROOT, file: FLAKY_SPEC, tests: ["12"], count: 3, workers: workers))
    assert_equal [3, 3, []], [T.must(r).runs, T.must(s).runs, workers.preload_failures]
    w = workers.get(ROOT, FLAKY, Runner::Scope::Alone, ["test_stable"], nil)
    w.close # a forked worker that ends is started again
    r, = Runner.run(Runner::Options.new(dir: ROOT, file: FLAKY, tests: ["test_stable"], count: 2, workers: workers))
    assert_equal 2, T.must(r).runs
    err = assert_raises(Runner::Error) do # a file that does not load still says why
      Runner.run(Runner::Options.new(dir: ROOT, file: CRASH, tests: ["test_crash"], count: 1, workers: workers))
    end
    assert_match "exit status 3", err.message
  ensure
    workers&.close
  end

  # If the helpers do not load in a preloader, workers start as new processes.
  def test_preload_falls_back
    workers = Runner::Workers.new(preload: true)
    assert_raises(Runner::Error) do
      Runner.run(Runner::Options.new(dir: ROOT, file: FLAKY, tests: ["test_stable"], count: 2, workers: workers,
                                     ruby: [RbConfig.ruby, "-e", "exit 3", "--"]))
    end
    assert_equal 1, workers.preload_failures.size
  ensure
    workers&.close
  end

  # A worker that dies is started again for the next call.
  def test_worker_restarts_after_it_dies
    workers = Runner::Workers.new
    opts = Runner::Options.new(dir: ROOT, file: FLAKY, tests: ["test_stable"], count: 2, workers: workers)
    Runner.run(opts)
    w = workers.get(ROOT, FLAKY, Runner::Scope::Alone, ["test_stable"], nil)
    w.close
    r, = Runner.run(opts)
    assert_equal [2, 2], [T.must(r).runs, workers.started]
  ensure
    workers&.close
  end

  # A skipping test gets one run, not its share of the budget, and does not
  # stop the tests after it.
  def test_run_budget_skipped_test
    results, = Runner.run_budget(
      [Runner::Target.new(dir: ROOT, file: FLAKY, test: "test_skip"),
       Runner::Target.new(dir: ROOT, file: FLAKY, test: "test_stable")],
      Runner::Budget.new(total: 4.0, max_runs: 100, conditions: [Runner::Condition.new, Runner::Condition.new(scope: Runner::Scope::WithFile)])
    )
    skip_r = T.must(results[0])
    stable = T.must(results[1])
    assert_equal ["skipped", 1], [skip_r.status, skip_r.skips]
    assert_equal "stable", stable.status
    assert_operator stable.runs, :>=, 1
  end

  # Unknown names fail before any of the budget is spent, not when their turn comes.
  def test_run_budget_unknown_test_fails_fast
    start = Runner.now
    err = assert_raises(Runner::Error) do
      Runner.run_budget(
        [Runner::Target.new(dir: ROOT, file: FLAKY, test: "test_stable"),
         Runner::Target.new(dir: ROOT, file: FLAKY, test: "test_does_not_exist")],
        Runner::Budget.new(total: 60.0, max_runs: 1000)
      )
    end
    assert_match "test_does_not_exist", err.message
    assert_operator Runner.now - start, :<, 30
  end

  # With on_missing, a test not in its file is skipped and reported to it,
  # and the others run; a file that does not load gives its tests an error.
  def test_run_budget_skips_missing_tests
    skipped = []
    results, stopped = Runner.run_budget(
      [Runner::Target.new(dir: ROOT, file: FLAKY, test: "test_does_not_exist"),
       Runner::Target.new(dir: ROOT, file: FLAKY, test: "test_stable"),
       Runner::Target.new(dir: ROOT, file: "#{FIXTURES}/flaky/no_such_test.rb", test: "3")],
      Runner::Budget.new(total: 3.0, max_runs: 20, on_missing: ->(location, why) { skipped << [location, why] })
    )
    assert_nil stopped
    assert_equal [["#{FLAKY}:test_does_not_exist", "no test there"]], skipped
    assert_equal [["test_stable", "stable"], ["3", "error"]], results.map { |r| [r.test, r.status] }
    assert_operator T.must(results.first).runs, :>=, 1
  end

  # The RSpec driver finds examples by line, id and description from one
  # dry run of the file, and still finds a group's line, as rspec FILE:LINE does.
  def test_missing_rspec_lookups
    names = {}
    whys = {}
    workers = Runner::Workers.new
    missing = Runner.missing(ROOT, FLAKY_SPEC, ["7", "[1:2]", "Flaky with shared state reads empty", "36", "20", "Flaky nothing"],
                             names: names, whys: whys, workers: workers)
    assert_equal ["20", "Flaky nothing"], missing
    assert_equal "Flaky waits for a worker", names["7"]
    assert_equal "Flaky is stable", names["[1:2]"]
    assert_equal "Flaky with shared state reads empty", names["Flaky with shared state reads empty"]
    assert_match "Loop handles a and 2 more", names["36"]
    assert_match "names 2 examples", whys["20"] # a group's line, which rspec FILE:LINE takes as both its examples
  ensure
    workers&.close
  end

  # A test that cannot be run is reported as an error, and the tests after it still run.
  def test_run_budget_keeps_going_after_error
    results, stopped = Runner.run_budget(
      [Runner::Target.new(dir: ROOT, file: CRASH, test: "test_crash"),
       Runner::Target.new(dir: ROOT, file: FLAKY, test: "test_stable")],
      Runner::Budget.new(total: 4.0, max_runs: 100)
    )
    assert_nil stopped
    assert_equal 2, results.size
    crash = T.must(results[0])
    stable = T.must(results[1])
    assert_equal "error", crash.status
    refute_empty crash.err
    assert_equal "stable", stable.status
    assert_operator stable.runs, :>=, 1
  end

  # Cancelling a run returns what finished before it, not nothing.
  def test_run_budget_cancelled_keeps_results
    results, stopped = Runner.run_budget(
      [Runner::Target.new(dir: ROOT, file: FLAKY, test: "test_stable"),
       Runner::Target.new(dir: ROOT, file: FLAKY, test: "test_foo")],
      Runner::Budget.new(total: 120.0, max_runs: 100_000),
      cancel: Cancel.new(timeout: 5.0)
    )
    assert_equal "deadline exceeded", stopped
    first = T.must(results.first)
    assert_equal ["test_stable", "stable"], [first.test, first.status]
    assert_operator first.runs, :>=, 1
  end
end
