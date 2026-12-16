# typed: true
# frozen_string_literal: true

require "test_helper"

class CLITest < Minitest::Test
  include Flakegate

  def run_cli(*args)
    out = StringIO.new
    err = StringIO.new
    code = Dir.chdir(ROOT) { CLI.run(args, out, err) }
    [code, out.string, err.string]
  end

  def test_stress_runs_command
    code, out, err = run_cli("stress", "--", "ruby", "-e", "puts RUBY_VERSION")
    assert_equal 0, code, err
    assert_includes out, RUBY_VERSION
  end

  def test_stress_passes_exit_code
    code, = run_cli("stress", "--", "ruby", "-e", "exit 7")
    assert_equal 7, code
    code, = run_cli("stress")
    assert_equal 2, code
  end

  # A test flakegate cannot run is reported, with exit code 2, not swallowed.
  def test_run_reports_errored_test
    [%w[-budget 3s], %w[-count 2]].each do |mode|
      code, out, err = run_cli("-test", "#{FIXTURES}/crash/crash_test.rb:test_crash", *mode)
      assert_equal 2, code, "#{mode}: stdout #{out} stderr #{err}"
      assert_includes out, "test_crash"
      assert_includes out, "could not finish running it"
    end
  end

  # Affected tests run nearest the change first, riskier first among equals.
  def test_prioritize
    t = ->(file, line, depth, risks = []) { Changes::Test.new(file: file, line: line, name: "", reason: "", depth: depth, risks: risks) }
    found = [t.("spec/a_spec.rb", 1, 3), t.("spec/b_spec.rb", 9, 1), t.("spec/b_spec.rb", 2, 1, ["sleeps"]), t.("spec/c_spec.rb", 5, 0)]
    got = CLI.send(:prioritize, found).map { |x| "#{x.file}:#{x.line}" }
    assert_equal %w[spec/c_spec.rb:5 spec/b_spec.rb:2 spec/b_spec.rb:9 spec/a_spec.rb:1], got
  end

  # A run well over its budget says what took the time.
  def test_over_budget_says_where_the_time_went
    slow = Runner::Result.new(file: "spec/a_spec.rb", test: "12", passes: 35, wall: 900.0)
    fast = Runner::Result.new(file: "spec/b_spec.rb", test: "3", passes: 100, wall: 10.0)
    msg = CLI.send(:over_budget, 120.0, 976.0, { "loading the app (once)" => 62.0, "rerunning tests" => 910.0, "tiny" => 0.2 }, [fast, slow])
    assert_equal "took 16m16s for a 2m0s budget: rerunning tests 15m10s; loading the app (once) 1m2s; " \
                 "the slowest test, spec/a_spec.rb:12, took 15m0s for 35 runs, 25.7s a run with starting and checks", msg
  end

  # Tests the budget never reached are listed; with -require-all they fail the run.
  def test_require_all_fails_on_tests_not_run
    args = ["-file", "#{FIXTURES}/slow/slow_file_test.rb", "-test", "test_slow,test_fast", "-budget", "1s", "-order=false", "-base-check=false", "-stress=false"]
    code, out, = run_cli(*args)
    assert_includes out, "not run: the budget ran out first"
    assert_equal 0, code, out
    code, out, = run_cli(*args, "-require-all")
    assert_equal 2, code, out
  end

  def test_run_count_flaky_exits_1
    code, out, = run_cli("-file", "#{FIXTURES}/flaky/flaky_test.rb", "-test", "test_foo,test_stable", "-count", "100")
    assert_equal 1, code, out
    assert_match(/FlakyTest#test_foo\s+\d+\/100 failed\s+flaky/, out)
    assert_includes out, "likely cause: async wait"
  end

  # The order check finds a test that fails after another, and fails the run.
  def test_run_reports_order_deps
    group = "#{FIXTURES}/order"
    code, out, err = run_cli("-test", "#{group}/victim_test.rb:VictimTest#test_victim,#{group}/polluter_test.rb:PolluterTest#test_polluter",
                             "-budget", "12s", "-stress=false")
    ["VictimTest#test_victim (#{group}/victim_test.rb:8) fails after PolluterTest#test_polluter (#{group}/polluter_test.rb:13) (test order, #{group})",
     "what to check: PolluterTest#test_polluter leaves state behind",
     "cache not empty",
     "reproduce: bundle exec ruby -Itest -e"].each { |want| assert_includes out, want }
    assert_equal 1, code, "stdout #{out} stderr #{err}"

    code, out, = run_cli("-test", "#{group}/victim_test.rb:VictimTest#test_victim", "-budget", "3s", "-stress=false", "-order=false")
    assert_equal 0, code, out
    refute_includes out, "test order"
  end

  def test_bad_flags
    assert_equal 2, run_cli("-no-such-flag").first
    assert_equal 2, run_cli("-count", "-1").first
    assert_equal 2, run_cli("-condition", "cpu=4", "-count", "1", "-test", "a_test.rb:test_a").first
    assert_equal 2, run_cli("-test", "test_a").first # no file
  end
end
