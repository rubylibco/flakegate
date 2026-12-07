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

  def test_run_count_flaky_exits_1
    code, out, = run_cli("-file", "#{FIXTURES}/flaky/flaky_test.rb", "-test", "test_foo,test_stable", "-count", "100")
    assert_equal 1, code, out
    assert_match(/FlakyTest#test_foo\s+\d+\/100 failed\s+flaky/, out)
    assert_includes out, "likely cause: async wait"
  end

  def test_bad_flags
    assert_equal 2, run_cli("-no-such-flag").first
    assert_equal 2, run_cli("-count", "-1").first
    assert_equal 2, run_cli("-condition", "cpu=4", "-count", "1", "-test", "a_test.rb:test_a").first
    assert_equal 2, run_cli("-test", "test_a").first # no file
  end
end
