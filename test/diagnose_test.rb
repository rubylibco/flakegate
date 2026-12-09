# typed: true
# frozen_string_literal: true

require "test_helper"

class DiagnoseTest < Minitest::Test
  include Flakegate

  ALONE = Runner::Scope::Alone
  FILE = Runner::Scope::WithFile

  def tally(scope, stress, passes, fails, tz = false, chaos = false, unordered = false, pair = false, travel = false)
    Runner::Tally.new(condition: Runner::Condition.new(scope: scope, stress: stress, tz: tz, chaos: chaos, unordered: unordered, pair: pair,
                                                       travel: travel),
                      passes: passes, fails: fails)
  end

  def result(passes:, fails:, failure:, tallies: [], leaked: 0, leak_runs: 0)
    Runner::Result.new(file: "a_test.rb", test: "test_a", passes: passes, fails: fails, first_failure: [failure], tallies: tallies,
                       leaked: leaked, leak_runs: leak_runs)
  end

  CASES = T.let([
    ["timeout message", { passes: 9, fails: 1, failure: "a_test.rb:22: worker did not finish within 10ms" }, "async wait", '"did not finish"'],
    ["Timeout::Error", { passes: 9, fails: 1, failure: "Timeout::Error: execution expired" }, "async wait", "\"Timeout\""],
    ["Capybara wait", { passes: 9, fails: 1, failure: "Capybara::ElementNotFound: Unable to find css \".done\"" }, "async wait", "Unable to find css"],
    ["out of local ports", { passes: 10, fails: 622, failure: "spec/client_spec.rb:59: Errno::EADDRNOTAVAIL: Can't assign requested address - connect(2) for 127.0.0.1:55454" },
     "out of ports or file handles", '"EADDRNOTAVAIL"'],
    ["out of local ports, message only", { passes: 9, fails: 1, failure: "connect(2): cannot assign requested address" }, "out of ports or file handles", "cannot assign"],
    ["out of file handles", { passes: 9, fails: 1, failure: "Errno::EMFILE: Too many open files @ rb_sysopen - /tmp/x" }, "out of ports or file handles", "EMFILE"],
    ["port in use", { passes: 9, fails: 1, failure: "Errno::EADDRINUSE: Address already in use - bind(2) for 0.0.0.0:8080" }, "network or port", "EADDRINUSE"],
    ["only with its file", { passes: 46, fails: 4, failure: "expected 1, got 2", tallies: [[ALONE, false, 25, 0], [FILE, false, 21, 4]] },
     "test order", "fails only with the rest of its file (4/25) and never alone (0/25)"],
    ["only alone", { passes: 46, fails: 4, failure: "expected 1, got 2", tallies: [[FILE, false, 25, 0], [ALONE, false, 21, 4]] },
     "test order", "fails only alone (4/25) and never with the rest of its file (0/25)"],
    ["more under stress", { passes: 53, fails: 7, failure: "expected 1, got 2", tallies: [[FILE, false, 20, 1], [ALONE, true, 13, 7], [ALONE, false, 20, 1]] },
     "timing", "fails more while the CPUs are busy (7/20 vs 2/42)"],
    # Stress runs alone, so a failure only under stress must not read as test order.
    ["only under stress", { passes: 14, fails: 3, failure: "expected 1, got 2", tallies: [[ALONE, false, 7, 0], [FILE, false, 7, 0], [ALONE, true, 0, 3]] },
     "timing", "fails more while the CPUs are busy (3/3 vs 0/14)"],
    ["only in another time zone", { passes: 40, fails: 20, failure: "expected: Mon, 07 Dec 2026\n     got: Tue, 08 Dec 2026",
                                    tallies: [[ALONE, false, 20, 0], [FILE, false, 20, 0], [ALONE, false, 0, 20, true]] },
     "time zone or date", "fails more when today's date differs from UTC's (20/20 vs 0/40)"],
    # A time zone run is not an alone run: it must not read as failing only alone.
    ["tz runs are not alone runs", { passes: 40, fails: 3, failure: "expected 1, got 2",
                                     tallies: [[ALONE, false, 20, 0], [FILE, false, 20, 0], [ALONE, false, 0, 3, true]] },
     "time zone or date", "(3/3 vs 0/40)"],
    ["only under chaos", { passes: 50, fails: 6, failure: "Expected: 1000\n  Actual: 994",
                           tallies: [[ALONE, false, 20, 0], [FILE, false, 20, 0], [ALONE, false, 10, 6, false, true]] },
     "thread scheduling", "fails more with threads switched and delayed at random (6/16 vs 0/40)"],
    # A timeout under chaos is still async wait: the message says what waited.
    ["timeout under chaos", { passes: 50, fails: 6, failure: "worker did not finish within 4ms",
                              tallies: [[ALONE, false, 20, 0], [FILE, false, 20, 0], [ALONE, false, 10, 6, false, true]] },
     "async wait", "fails more with threads switched"],
    ["only with unordered results", { passes: 40, fails: 12, failure: "Expected: \"first\"\n  Actual: \"third\"",
                                      tallies: [[ALONE, false, 20, 0], [FILE, false, 20, 0], [ALONE, false, 0, 12, false, false, true]] },
     "unordered results", "fails more with unordered results shuffled (12/12 vs 0/40)"],
    ["only as two copies", { passes: 40, fails: 5, failure: "someone else wrote the file",
                             tallies: [[ALONE, false, 20, 0], [FILE, false, 20, 0], [ALONE, false, 15, 5, false, false, false, true]] },
     "shared resource", "fails more when two copies run at once (5/20 vs 0/40)"],
    ["at the end of a month", { passes: 40, fails: 8, failure: "next month has no day 31",
                                tallies: [[ALONE, false, 20, 0], [FILE, false, 20, 0], [ALONE, false, 22, 8, false, false, false, false, true]] },
     "time zone or date", "fails more with the clock at the end of a day, month or year (8/30 vs 0/40)"],
    ["too few runs to tell", { passes: 3, fails: 2, failure: "expected 1, got 2", tallies: [[ALONE, false, 1, 0], [FILE, false, 2, 2]] }, "unknown", ""],
    ["leaked thread", { passes: 18, fails: 2, failure: "expected 3, got 4", leaked: 20, leak_runs: 20 },
     "leaked thread", "it leaves threads running after it ends (20 after 20 runs)"],
    # The failure's message outranks a leaked thread, which stays as evidence.
    ["duplicate row and a leak", { passes: 9, fails: 1, failure: "Validation failed: Number has already been taken", leaked: 1, leak_runs: 1 },
     "shared state or test order", "has already been taken\"; it leaves threads running after it ends (1 after 1 runs)"],
    ["duplicate row", { passes: 9, fails: 1, failure: "ActiveRecord::RecordInvalid: Validation failed: Email has already been taken" },
     "shared state or test order", "has already been taken"],
    ["no pattern", { passes: 18, fails: 2, failure: "expected 3, got 4", tallies: [[ALONE, false, 9, 1], [FILE, false, 9, 1]] }, "unknown", ""],
  ].freeze, T::Array[T.untyped])

  def test_explain
    CASES.each do |name, fields, cause, evidence|
      tallies = fields.fetch(:tallies, []).map { |t| T.unsafe(self).tally(*t) }
      d = Diagnose.explain(T.unsafe(self).result(**fields, tallies: tallies))
      refute_nil d, "#{name}: explain returned nil for a failing test"
      d = T.must(d)
      assert_equal cause, d.cause, "#{name}: #{d}"
      assert_includes d.evidence.join("; "), evidence, name
      refute_empty d.advice, name
    end
  end

  def test_explain_stable
    assert_nil Diagnose.explain(Runner::Result.new(file: "a_test.rb", test: "test_a", passes: 100))
  end
end
