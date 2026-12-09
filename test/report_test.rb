# typed: true
# frozen_string_literal: true

require "test_helper"

class ReportTest < Minitest::Test
  include Flakegate

  def test_markdown_report
    m = MdReport.new(
      base: "origin/main",
      budget: 120.0,
      reasons: {
        "spec/orders_spec.rb:4" => "changed",
        "spec/orders_spec.rb:12" => "uses changed Worker.timeout",
      },
      results: [
        Runner::Result.new(file: "spec/orders_spec.rb", test: "4", name: "Orders is stable", passes: 200),
        Runner::Result.new(
          file: "spec/orders_spec.rb", test: "12", name: "Orders checks out", passes: 40, fails: 10,
          tallies: [
            Runner::Tally.new(condition: Runner::Condition.new(scope: Runner::Scope::Alone), passes: 25, fails: 0),
            Runner::Tally.new(condition: Runner::Condition.new(scope: Runner::Scope::WithFile), passes: 15, fails: 10),
          ],
          first_failure: ["    spec/orders_spec.rb:14: checkout timed out"],
          repro: "bundle exec rspec spec/orders_spec.rb --seed 42"
        ),
      ],
      elapsed: 90.0
    )
    got = m.to_s

    [
      MD_MARKER,
      "### Flake check: 1 of 2 tests failed at least once",
      "| `Orders checks out` | `spec/orders_spec.rb:12` | uses changed Worker.timeout | 10/50 | **flaky: fails about 20% of runs**, likely async wait |",
      "| `Orders is stable` | `spec/orders_spec.rb:4` | changed | 0/200 | stable: fails <1.5% of runs (95% confidence) |",
      "By condition: alone: 0/25 failed · file: 10/25 failed",
      "spec/orders_spec.rb:14: checkout timed out",
      "**Likely cause: async wait.** The failure is a timeout (\"timed out\")",
      "bundle exec rspec spec/orders_spec.rb --seed 42",
      "budget 2m0s, took 1m30s, tests affected since `origin/main`",
    ].each { |want| assert_includes got, want }
    # Failing tests are listed before stable ones.
    assert_operator got.index("`Orders checks out` |"), :<, got.index("`Orders is stable` |")
  end

  def test_markdown_report_no_tests
    got = MdReport.new(base: "origin/main").to_s
    assert got.start_with?(MD_MARKER)
    assert_includes got, "no affected tests"
  end

  def test_markdown_report_skipped
    got = MdReport.new(results: [
      Runner::Result.new(file: "test/a_test.rb", test: "test_stable", name: "ATest#test_stable", passes: 100),
      Runner::Result.new(file: "test/a_test.rb", test: "test_integ", name: "ATest#test_integ", skips: 1),
    ]).to_s
    assert_includes got, "### Flake check: 2 tests, none failed (1 skipped)"
    assert_includes got, "| `ATest#test_integ` | `test/a_test.rb:test_integ` | 0/0 | skipped: skipped itself every run, so not checked |"
  end

  def test_markdown_report_error_and_stopped
    got = MdReport.new(
      stopped: "stopped early after 2 of 3 tests: interrupted",
      results: [
        Runner::Result.new(file: "test/a_test.rb", test: "test_stable", passes: 100),
        Runner::Result.new(file: "test/a_test.rb", test: "test_crash", passes: 4,
                           err: "test/a_test.rb failed before running any test: exit status 3"),
      ]
    ).to_s
    [
      "### Flake check: 2 tests, none failed (1 could not be run)",
      "**Stopped early:** stopped early after 2 of 3 tests: interrupted. The results below are partial.",
      "| `test_crash` | `test/a_test.rb:test_crash` | 0/4 | **error: could not finish running it after 4 runs: " \
      "test/a_test.rb failed before running any test: exit status 3** |",
      "Could not finish running it:",
    ].each { |want| assert_includes got, want }
    assert_operator got.index("`test_crash` |"), :<, got.index("`test_stable` |")
  end

  def test_markdown_report_leak
    leak = Runner::Result.new(file: "test/a_test.rb", test: "test_a", name: "ATest#test_a", passes: 12,
                              leaked: 12, leak_runs: 12, leak: ["thread is waiting, at:", "    test/a_test.rb:9:in 'pop'"])
    got = MdReport.new(base: "main", budget: 60.0, results: [Runner::Result.new(file: "test/a_test.rb", test: "test_b", passes: 9), leak]).to_s
    [
      "### Flake check: 2 tests, none failed (1 leaves threads running)",
      "| `ATest#test_a` | `test/a_test.rb:test_a` | 0/12 | stable: fails <22% of runs (95% confidence); leaves threads running |",
      "<code>ATest#test_a</code> stable: details</summary>",
      "**Leaves threads running:** 12 after 12 runs, about one or more per run. To fix it, stop every thread",
      "test/a_test.rb:9:in 'pop'",
    ].each { |want| assert_includes got, want }
    assert_operator got.index("ATest#test_a"), :<, got.index("test_b")
  end

  def test_markdown_report_state_left
    state = Runner::Result.new(file: "test/a_test.rb", test: "test_a", name: "ATest#test_a", passes: 12,
                               state_left: ['ENV["API_URL"] was set', "Cart.@@tax changed from 0.2 to 0.25"])
    got = MdReport.new(base: "main", budget: 60.0, results: [Runner::Result.new(file: "test/a_test.rb", test: "test_b", passes: 9), state]).to_s
    [
      "### Flake check: 2 tests, none failed (1 leaves state changed)",
      "| `ATest#test_a` | `test/a_test.rb:test_a` | 0/12 | stable: fails <22% of runs (95% confidence); leaves state changed |",
      "<code>ATest#test_a</code> stable: details</summary>",
      "**Leaves state changed.** To fix it, restore what it changes in teardown",
      "ENV[\"API_URL\"] was set\nCart.@@tax changed from 0.2 to 0.25\n",
    ].each { |want| assert_includes got, want }
    assert_operator got.index("ATest#test_a"), :<, got.index("test_b")
  end

  def test_markdown_report_suspects
    r = Runner::Result.new(file: "test/a_test.rb", test: "test_a", name: "ATest#test_a", passes: 36, fails: 4,
                           suspects: ["app/a.rb:16 runs only when it fails (in 4 of 4 failing runs, 0 of 36 passing)"])
    got = MdReport.new(results: [r]).to_s
    assert_includes got, "Where failing runs differ from passing ones:\n\n```text\napp/a.rb:16 runs only when it fails (in 4 of 4"
  end

  def test_signature
    assert_equal "Errno::ECONNREFUSED: Connection refused - connect(N) for ...:N",
                 Format.signature(["spec/a_spec.rb:12: Errno::ECONNREFUSED: Connection refused - connect(2) for \"127.0.0.1\":6379"])
    assert_equal "Expected N, got N.", Format.signature(["test/a_test.rb:5: Expected 1, got 2."])
  end

  # Three or more tests failing with one error are one cause, reported together.
  def test_markdown_report_clusters
    down = ->(t, port) { Runner::Result.new(file: "spec/#{t}_spec.rb", test: "1", name: t, passes: 8, fails: 2,
                                            first_failure: ["spec/#{t}_spec.rb:9: Redis::CannotConnectError: Error connecting to Redis on 127.0.0.1:#{port}"]) }
    other = Runner::Result.new(file: "spec/d_spec.rb", test: "1", name: "d", passes: 8, fails: 2, first_failure: ["spec/d_spec.rb:3: expected 1, got 2"])
    got = MdReport.new(results: [down.call("a", 6379), down.call("b", 6380), down.call("c", 6379), other]).to_s
    assert_includes got, "#### Tests that fail together"
    assert_includes got, "3 tests fail with the same error, `Redis::CannotConnectError: Error connecting to Redis on N.N.N.N:N`: `a`, `b`, `c`."
    refute_includes got, "`d`."
  end

  def test_markdown_report_order
    victim = Runner::GroupTest.new(key: "./spec/cache_spec.rb[1:1]", file: "spec/cache_spec.rb", line: 4, name: "Cache starts empty")
    polluter = Runner::GroupTest.new(key: "./spec/user_spec.rb[1:2]", file: "spec/user_spec.rb", line: 9, name: "User caches admin")
    got = MdReport.new(
      results: [Runner::Result.new(file: "spec/cache_spec.rb", test: "4", name: "Cache starts empty", passes: 100),
                Runner::Result.new(file: "spec/user_spec.rb", test: "9", name: "User caches admin", passes: 100)],
      order: [Runner::OrderDep.new(group: "spec", victim: victim, polluter: polluter,
                                   failure: ["spec/cache_spec.rb:5: cache not empty"],
                                   repro: "bundle exec rspec './spec/user_spec.rb[1:2]' './spec/cache_spec.rb[1:1]' --seed 7")]
    ).to_s
    ["### Flake check: 2 tests, 1 fails after another test",
     "#### Tests that fail after another test",
     "<code>Cache starts empty (spec/cache_spec.rb:4) fails after User caches admin (spec/user_spec.rb:9)</code> (<code>spec</code>)",
     "User caches admin leaves state behind",
     "spec/cache_spec.rb:5: cache not empty",
     "bundle exec rspec './spec/user_spec.rb[1:2]' './spec/cache_spec.rb[1:1]' --seed 7"].each do |want|
      assert_includes got, want
    end
  end

  def test_durations
    assert_equal "2m0s", Format.duration(120)
    assert_equal "1m30s", Format.duration(90)
    assert_equal "1.2s", Format.duration(1.2)
    assert_equal "250ms", Format.duration(0.25)
    assert_in_delta 90.0, Format.parse_duration("1m30s")
    assert_in_delta 0.5, Format.parse_duration("500ms")
    assert_in_delta 45.0, Format.parse_duration("45")
    assert_raises(ArgumentError) { Format.parse_duration("2 minutes") }
  end
end
