# typed: strict
# frozen_string_literal: true

module Flakegate
  # CLI is the flakegate command: it reruns Ruby tests many times and reports
  # which ones are flaky.
  #
  # With no -test flag it reruns the tests affected by the current branch,
  # spending a time budget across them:
  #
  #   flakegate -base main -budget 2m
  #
  # Or name the tests yourself, and run each a fixed number of times:
  #
  #   flakegate -test spec/orders_spec.rb:12,test/orders_test.rb:test_total -count 50
  #
  # To replay a failure seen under CPU stress, run any command while every CPU is busy:
  #
  #   flakegate stress -- bundle exec rspec spec/orders_spec.rb --seed 4242
  module CLI
    class << self
      extend T::Sig

      sig { params(argv: T::Array[String]).returns(T.noreturn) }
      def main(argv)
        cancel = Cancel.new
        trap("INT") { cancel.cancel!("interrupted") }
        exit(run(argv, $stdout, $stderr, cancel: cancel))
      end

      # run returns the exit code: 0 all stable, 1 a test failed at least once, 2
      # usage or run error, including a test it could not finish running (and,
      # with -require-all, a test the budget ran out before).
      sig { params(args: T::Array[String], stdout: T.any(IO, StringIO), stderr: T.any(IO, StringIO), cancel: Cancel).returns(Integer) }
      def run(args, stdout, stderr, cancel: Cancel.new)
        return run_stress(T.must(args[1..]), stdout, stderr) if args.first == "stress"

        start = Runner.now # -budget counts from here: finding tests and loading the app are part of it

        fs = Flags.new("flakegate", stderr)
        fs.define("base", :string, "main", "git ref to compare against; tests affected since its merge base are rerun")
        fs.define("file", :string, "", "test file the -test names are in, e.g. spec/orders_spec.rb (with -test)")
        fs.define("test", :string, "", "comma-separated tests to rerun instead of finding changed tests: " \
                                       "FILE:LINE, FILE:test_name, or names in -file")
        fs.define("budget", :duration, 60.0, "total time to spend rerunning tests")
        fs.define("max-runs", :int, 1000, "most runs per test within the budget")
        fs.define("max-tests", :int, 2000, "most affected tests to rerun: the ones that use the change most directly, and the tests that changed")
        fs.define("count", :int, 0, "run each test exactly this many times instead of using -budget")
        fs.define("condition", :string, "alone", "with -count: alone, file (the whole file in a random order), and optionally ,stress, ,tz, ,chaos, ,unordered, ,pair, ,travel or ,cold")
        fs.define("stress", :bool, true, "also run while every CPU is kept busy, to expose timing bugs")
        fs.define("chaos", :bool, true, "also run with threads switched and delayed at random and sleeps stretched, to expose races and fixed waits")
        fs.define("unordered", :bool, true, "also run with unordered results shuffled (SQL with no ORDER BY, Dir.children), " \
                                            "to expose tests that assume their order")
        fs.define("pair", :string, "auto", "also run two copies of each test at once, as parallel CI does, to expose shared ports, files " \
                                            "and keys: true, false, or auto (when the project uses parallel_tests, flatware, turbo_tests or parallelize)")
        fs.define("network", :bool, true, "report hosts beyond this machine and its private network that a test connects to")
        fs.define("travel", :bool, true, "also run with the clock moved to the end of a day, a month and a year, to expose date bugs")
        fs.define("cold", :bool, true, "also run each test as the first and only test in a new process, with nothing preloaded, " \
                                       "to expose tests that fail when nothing ran before them (#{Runner::COLD_RUNS} runs, each loading the app)")
        fs.define("seed", :int, 0, "with -count: run every time with this seed, to replay a run that failed")
        fs.define("tz", :bool, true, "also run in a time zone whose date differs from UTC's, to expose date and time zone bugs")
        fs.define("leaks", :bool, true, "report threads a test leaves running after it ends")
        fs.define("state", :bool, true, "report shared state a test leaves changed after it ends: env vars, globals, " \
                                        "class variables, mutable constants, the clock, the time zone and database rows")
        fs.define("trace", :bool, true, "rerun a flaky test with line tracing, to find the lines that run only when it fails")
        fs.define("order", :bool, true, "also run the tests in each test's directory together in shuffled orders, " \
                                        "to find tests that fail after another test (spends a quarter of -budget)")
        fs.define("base-check", :bool, true, "rerun tests that fail on the base commit too; a test that fails as often there " \
                                             "does not fail the run (spends up to -budget more, only when a test fails)")
        fs.define("require-all", :bool, false, "exit 2 when the budget runs out before every affected test has run; " \
                                               "by default those are listed and the exit code is the others'")
        fs.define("parallel", :int, default_parallel, "how many test files to run at once (rounds under CPU stress run alone)")
        fs.define("preload", :bool, true, "load the test helpers once and fork each test's process from that; turn off if the app breaks when forked")
        fs.define("markdown", :string, "", "also write the report as Markdown to this file, e.g. for a PR comment")
        fs.define("ruby", :string, "", "command that runs Ruby in the project (default \"bundle exec ruby\" with a Gemfile, else ruby)")
        begin
          fs.parse(args)
        rescue Flags::Error, Flags::Help
          return 2
        end
        base = fs.string("base")
        budget = fs.duration("budget")
        max_runs = fs.int("max-runs")
        count = fs.int("count")
        if count.negative? || !budget.positive? || max_runs < 1
          stderr.puts "flakegate: -count must be at least 0, -budget positive and -max-runs at least 1"
          return 2
        end
        begin
          condition = Runner::Condition.parse(fs.string("condition"))
        rescue ArgumentError => e
          stderr.puts "flakegate: -condition: #{e.message}"
          return 2
        end
        ruby = fs.string("ruby").empty? ? nil : fs.string("ruby").split
        pair = case fs.string("pair")
               when "auto" then Runner.parallel_project?(".")
               when "true" then true
               when "false" then false
               else
                 stderr.puts "flakegate: -pair: want true, false or auto, got #{fs.string("pair").inspect}"
                 return 2
               end

        names = fs.string("test").split(/,(?![^\[]*\])/).map(&:strip).reject(&:empty?)

        md = MdReport.new(base: base, budget: budget, count: count)
        markdown = fs.string("markdown")

        targets = T.let([], T::Array[Runner::Target])
        spent = T.let({}, T::Hash[String, Float]) # where the time went, for when it runs over
        if names.empty?
          begin
            found = Changes.find(".", base, cancel: cancel)
          rescue Changes::Error, Cancelled => e
            stderr.puts "flakegate: #{e.message}"
            return 2
          end
          spent["finding affected tests"] = Runner.now - start
          if found.empty?
            stdout.puts "no affected tests since #{base}"
            return write_markdown(markdown, md, stderr) ? 0 : 2
          end
          stdout.puts "#{Format.plural(found.size, "test")} affected since #{base}:"
          found = prioritize(found)
          max_tests = fs.int("max-tests")
          if max_tests.positive? && found.size > max_tests
            cut = T.must(found[max_tests - 1]).depth
            found = found.first(max_tests)
            how = cut >= Changes::DataFiles::APP_WIDE_DEPTH ? "then tests every config change reaches" : "up to #{Format.plural(cut, "step")} away"
            stdout.puts "  rerunning the #{max_tests} that use the change most directly (#{how}); -max-tests sets how many"
          end
          rows = found.map do |t|
            targets << Runner::Target.new(file: t.file, test: t.line.to_s, weight: t.weight)
            why = t.risks.empty? ? t.reason : "#{t.reason}; more runs: #{t.risks.join(", ")}"
            md.reasons[Runner.location(t.file, t.line.to_s)] = why
            ["  #{Runner.location(t.file, t.line.to_s)}", t.name, why]
          end
          stdout.print table(rows)
          stdout.puts
        else
          md.base = ""
          names.each do |n|
            file, test = Runner.split_location(n) || [fs.string("file"), n]
            if file.empty?
              stderr.puts "flakegate: -test #{n}: give it as FILE:LINE or FILE:name, or name the file with -file"
              return 2
            end
            targets << Runner::Target.new(file: file, test: test)
          end
        end

        workers = Runner::Workers.new(preload: fs.bool("preload"))
        # A test flakegate picked but cannot find (defined conditionally, left
        # out by a filter) is skipped with a warning, not allowed to stop the
        # others; a name given with -test is checked strictly, so a typo fails fast.
        not_found = T.let([], T::Array[String])
        on_missing = if names.empty?
                       lambda do |location, why|
                         not_found << location
                         stderr.puts "flakegate: skipping #{location}: #{why}"
                       end
                     end
        stopped = T.let(nil, T.nilable(String))
        begin
          if count.positive?
            results, stopped = run_count(targets, count, condition, ruby, cancel, fs.bool("leaks"), fs.bool("state"), fs.int("seed"))
          else
            # What finding the tests left of the budget, but at least a quarter of it, so some reruns happen.
            left = [budget - (Runner.now - start), budget / 4].max
            rerun_budget = fs.bool("order") ? left * 3 / 4 : left
            reruns_start = Runner.now
            results, stopped = Runner.run_budget(targets, Runner::Budget.new(
              total: rerun_budget, max_runs: max_runs, conditions: conditions(fs.bool("stress"), fs.bool("tz"), fs.bool("chaos"), fs.bool("unordered"), pair, fs.bool("travel"), fs.bool("cold")), ruby: ruby,
              workers: workers, leaks: fs.bool("leaks"), state: fs.bool("state"), trace: fs.bool("trace"), network: fs.bool("network"),
              parallel: [fs.int("parallel"), 1].max, on_missing: on_missing
            ), cancel: cancel)
            spent["rerunning tests"] = Runner.now - reruns_start
            order_left = budget - (Runner.now - start)
            if fs.bool("order") && stopped.nil? && order_left.positive?
              order_start = Runner.now
              begin
                md.order = find_order_deps(targets, results, order_left, workers, ruby, cancel)
              rescue Cancelled => e
                stopped = e.message
              end
              spent["looking for test order dependencies"] = Runner.now - order_start
            end
          end
          if fs.bool("base-check") && !md.base.empty? && stopped.nil?
            base_start = Runner.now
            stopped = check_base(stdout, base, results, budget, workers, ruby, cancel, md.on_base)
            spent["checking failing tests on base"] = Runner.now - base_start if md.on_base.any?
          end
        rescue Runner::Error, Cancelled => e
          stderr.puts "flakegate: #{e.message}"
          return 2
        ensure
          workers.close
        end
        workers.preload_failures.each { |f| stderr.puts "flakegate: could not preload #{f}; starting each test's process instead" }
        if results.empty? && stopped
          stderr.puts "flakegate: #{stopped}"
          return 2
        end

        code = 0
        rows = results.map do |r|
          on_base = md.on_base[r.location]
          code = 1 if r.fails.positive? && code.zero? && (on_base.nil? || on_base.blames)
          code = 2 unless r.err.empty?
          verdict = Format.verdict(r)
          verdict += "; #{on_base}" if on_base
          [r.location, r.display_name, "#{r.fails}/#{r.runs} failed", r.status, verdict]
        end
        stdout.print table(rows)
        results.each { |r| print_details(stdout, r, md.on_base[r.location]) if Format.needs_details(r) }
        Format.clusters(results).each do |sig, rs|
          stdout.puts "\n#{rs.size} tests fail with the same error: #{sig}"
          rs.each { |r| stdout.puts "  #{r.location}  #{r.display_name}" }
          stdout.puts "  what to check: #{Format::CLUSTER_ADVICE}"
        end
        code = 1 if md.order.any? && code.zero?
        md.order.each { |d| print_order_dep(stdout, d) }
        md.results = results
        md.elapsed = Runner.now - start
        stdout.puts "\n#{Format.plural(results.size, "test")} in #{Format.duration(md.elapsed.round(1))}"
        unrun = results.count { |r| r.status == "not run" }
        if unrun.positive?
          stdout.puts "#{Format.plural(unrun, "test")} not run: the budget ran out first; a larger -budget would check them"
          code = 2 if fs.bool("require-all")
        end
        # The base check is documented to spend up to -budget more, so it does not count as running over.
        if count.zero? && md.elapsed - spent.fetch("checking failing tests on base", 0.0) > (budget * 1.2) + 5
          spent["loading the app (once)"] = workers.boot_seconds if workers.boot_seconds >= 1
          stdout.puts over_budget(budget, md.elapsed, spent, results)
        end
        stdout.puts "#{Format.plural(not_found.size, "affected test")} skipped: not found in #{not_found.size == 1 ? "its file" : "their files"}" if not_found.any?
        if stopped # stopped early, e.g. interrupted: the results above are partial
          md.stopped = "stopped early after #{results.size} of #{Format.plural(targets.size, "test")}: #{stopped}"
          stderr.puts "flakegate: #{md.stopped}"
          code = 2
        end
        return 2 unless write_markdown(markdown, md, stderr)

        code
      end

      # run_stress runs a command while every CPU is kept busy, and returns its exit code.
      sig { params(args: T::Array[String], stdout: T.any(IO, StringIO), stderr: T.any(IO, StringIO)).returns(Integer) }
      def run_stress(args, stdout, stderr)
        args = T.must(args[1..]) if args.first == "--"
        if args.empty?
          stderr.puts "usage: flakegate stress -- <command> [args...]"
          return 2
        end
        stop = Runner.stress(Runner.cpus)
        begin
          if stdout.is_a?(IO) && stderr.is_a?(IO)
            pid = T.unsafe(Process).spawn(*args, out: stdout, err: stderr)
          else # copy into the given writers, e.g. in tests
            r_out, w_out = IO.pipe
            r_err, w_err = IO.pipe
            pid = T.unsafe(Process).spawn(*args, out: w_out, err: w_err)
            [w_out, w_err].each(&:close)
            copy_err = Thread.new { stderr.write(r_err.read) }
            stdout.write(r_out.read)
            copy_err.join
          end
          T.must(Process.wait2(pid)).last.exitstatus || 2
        rescue SystemCallError => e
          stderr.puts "flakegate stress: #{e.message}"
          2
        ensure
          stop.call
        end
      end

      # default_parallel is half the CPUs, so calm rounds stay calm enough to
      # compare with rounds under stress.
      sig { returns(Integer) }
      def default_parallel = [Runner.cpus / 2, 1].max

      # conditions are the settings budget runs rotate through: the test alone,
      # the test with the rest of its file in a random order, and optionally
      # the test alone while every CPU is kept busy, and alone in a time zone
      # whose date differs from UTC's, alone under chaos, alone with
      # unordered results shuffled, and cold: first and alone in a new process.
      sig do
        params(stress: T::Boolean, tz: T::Boolean, chaos: T::Boolean, unordered: T::Boolean, pair: T::Boolean, travel: T::Boolean,
               cold: T::Boolean).returns(T::Array[Runner::Condition])
      end
      def conditions(stress, tz = true, chaos = true, unordered = true, pair = false, travel = true, cold = true)
        cs = [Runner::Condition.new(scope: Runner::Scope::Alone), Runner::Condition.new(scope: Runner::Scope::WithFile)]
        # Early in the rotation: three runs settle it, and its first one says what loading the app costs.
        cs << Runner::Condition.new(scope: Runner::Scope::Alone, cold: true) if cold
        cs << Runner::Condition.new(scope: Runner::Scope::Alone, stress: true) if stress
        cs << Runner::Condition.new(scope: Runner::Scope::Alone, tz: true) if tz
        cs << Runner::Condition.new(scope: Runner::Scope::Alone, chaos: true) if chaos
        cs << Runner::Condition.new(scope: Runner::Scope::Alone, unordered: true) if unordered
        cs << Runner::Condition.new(scope: Runner::Scope::Alone, pair: true) if pair
        cs << Runner::Condition.new(scope: Runner::Scope::Alone, travel: true) if travel
        cs
      end

      private

      # prioritize orders affected tests by how directly they use the change:
      # tests that changed, then those that call it, and so on; within that,
      # riskier first, then by file and line. Tests run in this order, so a
      # budget too small for all of them is spent on the likeliest.
      sig { params(found: T::Array[Changes::Test]).returns(T::Array[Changes::Test]) }
      def prioritize(found) = found.sort_by { |t| [t.depth, -t.weight, t.file, t.line] }

      # over_budget explains a run that took well over its budget: what took
      # the time, and the test that took the most.
      sig { params(budget: Float, elapsed: Float, spent: T::Hash[String, Float], results: T::Array[Runner::Result]).returns(String) }
      def over_budget(budget, elapsed, spent, results)
        parts = spent.select { |_, s| s >= 1 }.sort_by { |_, s| -s }.map { |what, s| "#{what} #{Format.duration(s.round)}" }
        slowest = results.max_by(&:wall)
        if slowest && slowest.wall >= 1
          per = slowest.runs.positive? ? ", #{Format.duration((slowest.wall / slowest.runs).round(1))} a run with starting and checks" : ""
          parts << "the slowest test, #{slowest.location}, took #{Format.duration(slowest.wall.round)} for #{Format.plural(slowest.runs, "run")}#{per}"
        end
        "took #{Format.duration(elapsed.round)} for a #{Format.duration(budget)} budget: #{parts.join("; ")}"
      end

      # write_markdown writes the Markdown report to path, if one was given.
      sig { params(path: String, md: MdReport, stderr: T.any(IO, StringIO)).returns(T::Boolean) }
      def write_markdown(path, md, stderr)
        File.write(path, md.to_s) unless path.empty?
        true
      rescue SystemCallError => e
        stderr.puts "flakegate: #{e.message}"
        false
      end

      # check_base reruns each test that failed on the merge base of base and
      # HEAD, splitting total between them, and records in on_base, by
      # location, whether the branch made it fail. If the base commit cannot
      # be checked out, each failing test is recorded as unchecked, so it still
      # fails the run. It returns why the run stopped, if it was cancelled.
      sig do
        params(stdout: T.any(IO, StringIO), base: String, results: T::Array[Runner::Result], total: Float, workers: Runner::Workers,
               ruby: T.nilable(T::Array[String]), cancel: Cancel, on_base: T::Hash[String, BaseCheck::Outcome]).returns(T.nilable(String))
      end
      def check_base(stdout, base, results, total, workers, ruby, cancel, on_base)
        failing = results.select { |r| r.fails.positive? && r.err.empty? }
        return nil if failing.empty?

        begin
          wt = BaseCheck::Worktree.open(".", base, cancel: cancel)
        rescue BaseCheck::Error => e
          failing.each { |r| on_base[r.location] = BaseCheck::Outcome.new(kind: BaseCheck::Kind::Unchecked, commit: base, err: e.message) }
          return nil
        rescue Cancelled => e
          return e.message
        end
        begin
          stdout.puts "rerunning #{Format.plural(failing.size, "failing test")} on base #{wt.commit}, to see if it failed before this change\n\n"
          deadline = Runner.now + total
          failing.each_with_index do |r, i|
            share = (deadline - Runner.now) / (failing.size - i)
            o = wt.check(r, share, ruby: ruby, workers: workers, cancel: cancel)
            return cancel.reason if cancel.reason # an interrupted check says nothing about base

            on_base[r.location] = o
          end
        rescue Cancelled => e
          return e.message
        ensure
          wt.close
        end
        nil
      end

      # print_details explains a failing test: where it fails, what it
      # printed, how to replay it, and, if it was checked, whether it failed
      # before this change.
      sig { params(w: T.any(IO, StringIO), r: Runner::Result, on_base: T.nilable(BaseCheck::Outcome)).void }
      def print_details(w, r, on_base = nil)
        w.puts "\n#{r.display_name} #{r.status}"
        w.puts "  compared with base: #{on_base}" if on_base
        unless r.err.empty?
          w.puts "  could not finish running it:"
          r.err.strip.lines.each { |l| w.puts "    #{l.chomp}" }
        end
        if (d = Diagnose.explain(r))
          w.puts "  likely cause: #{d}"
          w.puts "  what to check: #{d.advice}"
        end
        if r.tallies.size > 1
          w.puts "  by condition: #{r.tallies.map { |t| "#{t.condition} #{t.fails}/#{t.passes + t.fails} failed" }.join(", ")}"
        end
        if r.suspects.any?
          w.puts "  where failing runs differ:"
          r.suspects.each { |l| w.puts "    #{l}" }
        end
        if r.first_failure&.any?
          w.puts "  first failure:"
          Array(r.first_failure).each { |l| w.puts "    #{l.strip}" }
        end
        if r.leaked.positive?
          w.puts "  leaves threads running: #{Format.leak_summary(r)}"
          w.puts "  to fix the leak: #{Format::LEAK_ADVICE}"
          w.puts "  first thread left running:"
          r.leak.each { |l| w.puts "    #{l.strip}" }
        end
        if r.files_left.positive?
          w.puts "  leaves files open: #{Format.files_summary(r)}"
          w.puts "  to fix it: #{Format::FILES_ADVICE}"
        end
        if r.network.any?
          w.puts "  talks to the network: #{r.network.join(", ")}"
          w.puts "  to fix it: #{Format::NETWORK_ADVICE}"
        end
        if r.state_left.any?
          w.puts "  leaves state changed:"
          r.state_left.each { |l| w.puts "    #{l}" }
          w.puts "  to fix it: #{Format::STATE_ADVICE}"
        end
        w.puts "  reproduce: #{Format.repro(r)}" unless Format.repro(r).empty?
      end

      # find_order_deps checks the directory of each target's file for
      # order-dependent tests, splitting total between them, and keeps those
      # where the victim or the polluter is a target, so a change is not
      # blamed for problems it does not touch.
      sig do
        params(targets: T::Array[Runner::Target], results: T::Array[Runner::Result], total: Float, workers: Runner::Workers,
               ruby: T.nilable(T::Array[String]), cancel: Cancel).returns(T::Array[Runner::OrderDep])
      end
      def find_order_deps(targets, results, total, workers, ruby, cancel)
        groups = targets.map { |t| [t.dir, File.dirname(t.file), Runner.framework(t.file)] }.uniq
        is_target = results.to_h { |r| [[r.file, r.name], true] }
        target = ->(t) { is_target.key?([t.file, t.name]) }
        deps = T.let([], T::Array[Runner::OrderDep])
        deadline = Runner.now + total
        groups.each_with_index do |(dir, group, fw), i|
          share = (deadline - Runner.now) / (groups.size - i)
          found, = Runner::Order.new(workers: workers, ruby: ruby, cancel: cancel).find_order_deps(dir, group, fw, share)
          # A group whose tests cannot all run together is not checked; the reruns already reported on its tests.
          deps.concat(found.select { |d| target.(d.victim) || (d.polluter && target.(T.must(d.polluter))) })
        end
        deps
      end

      # print_order_dep explains an order-dependent test.
      sig { params(w: T.any(IO, StringIO), d: Runner::OrderDep).void }
      def print_order_dep(w, d)
        w.puts "\n#{Format.order_title(d)} (test order, #{d.group})"
        w.puts "  it passes on its own, and fails when run in the same process after the other test"
        w.puts "  what to check: #{Format.order_advice(d)}"
        if d.failure.any?
          w.puts "  failure:"
          d.failure.each { |l| w.puts "    #{l.strip}" }
        end
        w.puts "  reproduce: #{d.repro}"
      end

      # run_count runs each file's targets in one driver call, count times each.
      sig { params(targets: T::Array[Runner::Target], count: Integer, cond: Runner::Condition, ruby: T.nilable(T::Array[String]), cancel: Cancel, leaks: T::Boolean, state: T::Boolean,
                     seed: Integer).returns([T::Array[Runner::Result], T.nilable(String)]) }
      def run_count(targets, count, cond, ruby, cancel, leaks, state, seed = 0)
        results = T.let([], T::Array[Runner::Result])
        targets.group_by { |t| [t.dir, t.file] }.each do |(dir, file), ts|
          tests = ts.map(&:test)
          begin
            results.concat(Runner.run(Runner::Options.new(dir: dir, file: file, tests: tests, count: count,
                                                          condition: cond, ruby: ruby, cancel: cancel, leaks: leaks, state: state,
                                                          seed: seed.positive? ? seed : nil, same_seed: seed.positive?)))
          rescue Cancelled => e
            return [results, e.message]
          rescue Runner::Error => e # record it on this file's tests and go on with the others
            results.concat(tests.map { |t| Runner::Result.new(file: file, test: t, err: e.message) })
          end
        end
        [results, nil]
      end

      # table lays rows out in columns two spaces apart, like Go's tabwriter.
      sig { params(rows: T::Array[T::Array[String]]).returns(String) }
      def table(rows)
        widths = T.let([], T::Array[Integer])
        rows.each { |row| T.must(row[0..-2]).each_with_index { |c, i| widths[i] = [widths[i] || 0, c.size].max } }
        rows.map do |row|
          cells = row.each_with_index.map { |c, i| i < row.size - 1 ? c.ljust(T.must(widths[i]) + 2) : c }
          "#{cells.join}\n"
        end.join
      end
    end
  end
end
