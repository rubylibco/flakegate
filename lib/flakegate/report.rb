# typed: strict
# frozen_string_literal: true

module Flakegate
  # MD_MARKER starts every Markdown report, so the GitHub Action can find and
  # update its own PR comment instead of adding a new one each push.
  MD_MARKER = "<!-- flakegate -->"

  # MdReport is the Markdown version of a run, for a PR comment or job summary.
  class MdReport < T::Struct
    extend T::Sig

    prop :base, String, default: "" # git ref the tests were found against; empty when named by hand
    prop :budget, Float, default: 60.0 # seconds
    prop :count, Integer, default: 0 # fixed runs per test; 0 when the budget was used
    prop :reasons, T::Hash[String, String], default: {} # location -> why the test was picked
    prop :results, T::Array[Runner::Result], default: []
    prop :order, T::Array[Runner::OrderDep], default: [] # tests that fail after another test
    prop :on_base, T::Hash[String, BaseCheck::Outcome], default: {} # location -> the failing test rerun on the base commit
    prop :elapsed, Float, default: 0.0 # seconds
    prop :stopped, String, default: "" # why the run ended before every test was checked; empty if it did not

    sig { returns(String) }
    def to_s
      b = +"#{MD_MARKER}\n"

      if results.empty?
        b << "### Flake check: no affected tests\n\nNo test reaches code changed since `#{base}`.\n"
        return b
      end

      already = results.count { |r| r.fails.positive? && on_base[r.location]&.blames == false }
      bad = results.count { |r| r.fails.positive? } - already
      skipped = results.count { |r| r.status == "skipped" }
      errored = results.count { |r| r.status == "error" }
      unrun = results.count { |r| r.status == "not run" }
      notes = []
      notes << "#{already} more failed as often before this change" if already.positive?
      notes << "#{errored} could not be run" if errored.positive?
      notes << "#{skipped} skipped" if skipped.positive?
      notes << "#{unrun} not run before the budget ran out" if unrun.positive?
      leaking = results.count { |r| r.leaked.positive? }
      if leaking == 1
        notes << "1 leaves threads running"
      elsif leaking > 1
        notes << "#{leaking} leave threads running"
      end
      opening = results.count { |r| r.files_left.positive? }
      notes << "#{opening} #{opening == 1 ? "leaves" : "leave"} files open" if opening.positive?
      talking = results.count { |r| r.network.any? }
      notes << "#{talking} #{talking == 1 ? "talks" : "talk"} to the network" if talking.positive?
      changing = results.count { |r| r.state_left.any? }
      if changing == 1
        notes << "1 leaves state changed"
      elsif changing > 1
        notes << "#{changing} leave state changed"
      end
      note = notes.empty? ? "" : " (#{notes.join(", ")})"
      order_note = if order.size == 1
                     ", 1 fails after another test"
                   elsif order.size > 1
                     ", #{order.size} fail after other tests"
                   else
                     ""
                   end
      b << if order.any? && bad.zero?
             "### Flake check: #{Format.plural(results.size, "test")}#{order_note}#{note}\n\n"
           elsif bad.positive?
             "### Flake check: #{bad} of #{Format.plural(results.size, "test")} failed at least once#{order_note}#{note}\n\n"
           elsif already.positive?
             "### Flake check: #{Format.plural(results.size, "test")}, none made flaky by this change#{note}\n\n"
           elsif !note.empty?
             "### Flake check: #{Format.plural(results.size, "test")}, none failed#{note}\n\n"
           else
             "### Flake check: #{Format.plural(results.size, "test")}, all stable\n\n"
           end
      b << "**Stopped early:** #{cell(stopped)}. The results below are partial.\n\n" unless stopped.empty?

      with_why = !reasons.empty?
      b << if with_why
             "| Test | Location | Why picked | Failed runs | Result |\n| --- | --- | --- | --- | --- |\n"
           else
             "| Test | Location | Failed runs | Result |\n| --- | --- | --- | --- |\n"
           end
      sorted_bad(results).each do |r|
        result = cell("#{r.status}: #{Format.verdict(r)}")
        checked = on_base[r.location]
        result = "**#{result}**" if (r.fails.positive? && (checked.nil? || checked.blames)) || !r.err.empty?
        if r.fails.positive?
          d = Diagnose.explain(r)
          result += ", likely #{d.cause}" if d && d.cause != "unknown"
          result += "; #{cell(checked.to_s)}" if checked
        end
        cells = ["`#{cell(r.display_name)}`", "`#{r.location}`"]
        cells << cell(reasons.fetch(r.location, "")) if with_why
        cells << "#{r.fails}/#{r.runs}" << result
        b << "| #{cells.join(" | ")} |\n"
      end

      results.each do |r|
        next unless Format.needs_details(r)

        what = Format.repro(r).empty? ? "details" : "details and reproduce command"
        b << "\n<details><summary><code>#{html(r.display_name)}</code> #{r.status}: #{what}</summary>\n\n"
        b << "**Compared with base:** #{cell(on_base[r.location].to_s)}.\n\n" if on_base[r.location]
        b << "Could not finish running it:\n\n```text\n#{r.err.strip}\n```\n\n" unless r.err.empty?
        d = Diagnose.explain(r)
        if d
          ev = cell(d.evidence.join("; "))
          ev = "#{T.must(ev[0]).upcase}#{ev[1..]}." unless ev.empty?
          b << "**Likely cause: #{d.cause}.** #{ev}\n\n"
          b << "What to check: #{d.advice}.\n\n"
        end
        if r.tallies.size > 1
          b << "By condition: #{r.tallies.map { |t| "#{t.condition}: #{t.fails}/#{t.passes + t.fails} failed" }.join(" · ")}\n\n"
        end
        if r.suspects.any?
          b << "Where failing runs differ from passing ones:\n\n```text\n"
          r.suspects.each { |l| b << "#{l}\n" }
          b << "```\n\n"
        end
        if r.first_failure&.any?
          b << "First failure:\n\n```text\n"
          Array(r.first_failure).each { |l| b << "#{l.strip}\n" }
          b << "```\n\n"
        end
        if r.leaked.positive?
          b << "**Leaves threads running:** #{Format.leak_summary(r)}. To fix it, #{Format::LEAK_ADVICE}.\n\n"
          b << "First thread left running:\n\n```text\n"
          r.leak.each { |l| b << "#{l.rstrip}\n" }
          b << "```\n\n"
        end
        if r.files_left.positive?
          b << "**Leaves files open:** #{Format.files_summary(r)}. To fix it, #{Format::FILES_ADVICE}.\n\n"
        end
        if r.network.any?
          b << "**Talks to the network:** #{r.network.map { |h| "`#{h}`" }.join(", ")}. To fix it, #{Format::NETWORK_ADVICE}.\n\n"
        end
        if r.state_left.any?
          b << "**Leaves state changed.** To fix it, #{Format::STATE_ADVICE}.\n\n```text\n"
          r.state_left.each { |l| b << "#{l}\n" }
          b << "```\n\n"
        end
        b << "Reproduce:\n\n```sh\n#{Format.repro(r)}\n```\n\n" unless Format.repro(r).empty?
        b << "</details>\n"
      end

      Format.clusters(results).each_with_index do |(sig, rs), i|
        b << "\n#### Tests that fail together\n\n" if i.zero?
        b << "#{rs.size} tests fail with the same error, `#{cell(sig)}`: #{rs.map { |r| "`#{cell(r.display_name)}`" }.join(", ")}. " \
             "#{Format::CLUSTER_ADVICE}.\n\n"
      end

      if order.any?
        b << "\n#### Tests that fail after another test\n\nEach passes on its own, and fails when run in the same process after the other test.\n"
        order.each do |d|
          b << "\n<details><summary><code>#{html(Format.order_title(d))}</code> (<code>#{html(d.group)}</code>)</summary>\n\n"
          b << "What to check: #{cell(Format.order_advice(d))}.\n\n"
          if d.failure.any?
            b << "Failure:\n\n```text\n"
            d.failure.each { |l| b << "#{l.strip}\n" }
            b << "```\n\n"
          end
          b << "Reproduce:\n\n```sh\n#{d.repro}\n```\n\n</details>\n"
        end
      end

      how = count.positive? ? "#{count} runs per test" : "budget #{Format.duration(budget)}"
      b << "\n<sub>#{how}, took #{Format.duration(elapsed.round)}"
      b << ", tests affected since `#{base}`" unless base.empty?
      b << ". Stable means no failure seen; the bound is how often it could still fail.</sub>\n"
      b
    end

    private

    # sorted_bad lists failing, flaky, errored and leaking tests first, keeping the order within each group.
    sig { params(rs: T::Array[Runner::Result]).returns(T::Array[Runner::Result]) }
    def sorted_bad(rs)
      bad, good = rs.partition { |r| Format.needs_details(r) }
      bad + good
    end

    # cell makes text safe inside a Markdown table cell.
    sig { params(s: String).returns(String) }
    def cell(s) = s.gsub("|", "\\|").tr("\n", " ")

    sig { params(s: String).returns(String) }
    def html(s) = s.gsub("&", "&amp;").gsub("<", "&lt;").gsub(">", "&gt;")
  end

  # Format holds the wording shared by the terminal and Markdown reports.
  module Format
    # LEAK_ADVICE says how to stop a test leaving threads running.
    LEAK_ADVICE = "stop every thread the test starts before it returns: join it, or signal it to stop through a Queue or a flag"
    # MIN_CLUSTER is how many tests failing with one error make a cluster.
    MIN_CLUSTER = 3
    # CLUSTER_ADVICE says what tests failing with one error have in common.
    CLUSTER_ADVICE = "One cause likely breaks them all, often a service, the network or the machine rather than each test: " \
                     "fix it once, where they share it"
    # FILES_ADVICE says how to stop a test leaving files open.
    FILES_ADVICE = "close what the test opens: use the block form (File.open(path) { ... }) or close it in an ensure or teardown; " \
                   "each run that leaves one open brings the process nearer its limit on open files, where every test fails"
    # NETWORK_ADVICE says how to stop a test depending on a real service.
    NETWORK_ADVICE = "stub the service (WebMock, VCR) or run a fake in-process; a test that talks to a real service fails " \
                     "whenever the service or the network does, often with many other tests at once"
    # STATE_ADVICE says how to stop a test leaving shared state changed.
    STATE_ADVICE = "restore what it changes in teardown or an after hook (env vars, globals, class settings, caches), " \
                   "undo time travel (travel_back, Timecop.return), and create database rows inside the test's transaction; " \
                   "a later test that depends on it fails only after this one"

    class << self
      extend T::Sig

      # repro is the command to replay r's failure: the framework's own,
      # which is a cold run, when it fails on first use in a process, else
      # the one that replays its first failed run.
      sig { params(r: Runner::Result).returns(String) }
      def repro(r)
        return r.cold_repro if !r.cold_repro.empty? && Diagnose.explain(r)&.cause == "first use in a process"

        r.repro
      end

      # needs_details reports whether a test gets a details section: it failed,
      # errored, left threads running or left state changed.
      sig { params(r: Runner::Result).returns(T::Boolean) }
      def needs_details(r)
        r.fails.positive? || !r.err.empty? || r.leaked.positive? || r.state_left.any? || r.network.any? || r.files_left.positive?
      end

      # files_summary says how many files a test left open, e.g. "12 after 12 runs, the first tmp/out.csv".
      sig { params(r: Runner::Result).returns(String) }
      def files_summary(r)
        s = "#{r.files_left} after #{plural(r.files_runs, "run")}"
        s += ", the first #{r.file_left}" unless r.file_left.empty?
        s
      end

      # clusters groups the failed tests in results by the error they failed
      # with (signature), keeping groups of MIN_CLUSTER or more, largest first.
      # Most flaky tests fail together with others that share their cause,
      # usually the network, a service or the machine (Parry et al.,
      # "Systemic Flakiness", EASE 2025): one fix for the shared cause fixes
      # them all, and none of them is flaky by itself.
      sig { params(results: T::Array[Runner::Result]).returns(T::Array[[String, T::Array[Runner::Result]]]) }
      def clusters(results)
        failed = results.select { |r| r.fails.positive? && r.first_failure&.any? }
        failed.group_by { |r| signature(Array(r.first_failure)) }
              .reject { |sig, rs| sig.empty? || rs.size < MIN_CLUSTER }
              .sort_by { |sig, rs| [-rs.size, sig] }
      end

      # signature is a failure's error without what differs between tests:
      # its location, numbers, ids and quoted values, e.g. "Errno::ECONNREFUSED:
      # Connection refused - connect(N) for ...".
      sig { params(lines: T::Array[String]).returns(String) }
      def signature(lines)
        line = lines.find { |l| l.match?(/[A-Z]\w*(::\w+)*(Error|Exception|Refused|Timeout|NotFound|Invalid)\b|Errno::/) } || lines.first.to_s
        line.sub(/\A\S+:\d+:(in [^:]+:)?\s*/, "")
            .gsub(/"[^"]*"|'[^']*'/, "...")
            .gsub(/0x\h+/, "N").gsub(/\d+/, "N")
            .strip[0, 120].to_s
      end

      # order_title says which test fails after which, e.g. "Order totals (spec/a_spec.rb:9) fails after Cart (spec/b_spec.rb:4)".
      sig { params(d: Runner::OrderDep).returns(String) }
      def order_title(d)
        victim = "#{d.victim.name} (#{d.victim.location})"
        return "#{victim} fails after some other tests in #{d.group}" unless d.polluter

        polluter = T.must(d.polluter)
        "#{victim} fails after #{polluter.name} (#{polluter.location})"
      end

      # order_advice says how to fix an order-dependent test.
      sig { params(d: Runner::OrderDep).returns(String) }
      def order_advice(d)
        state = "(a global, class attribute, cache, env var, stub or database row)"
        victim = d.victim.name
        unless d.polluter
          return "a test that runs before it leaves state behind #{state} that it depends on; " \
                 "restore that state in an after hook, or have #{victim} set up its own"
        end

        polluter = T.must(d.polluter).name
        "#{polluter} leaves state behind #{state} that #{victim} depends on; restore it in an after hook in #{polluter}, " \
          "or have #{victim} set up its own"
      end

      # verdict says what the runs show about how often the test fails, and
      # whether it leaves threads running or state changed.
      sig { params(r: Runner::Result).returns(String) }
      def verdict(r)
        v = fail_verdict(r)
        v += "; leaves threads running" if r.leaked.positive?
        v += "; leaves state changed" if r.state_left.any?
        v += "; talks to the network" if r.network.any?
        v += "; leaves files open" if r.files_left.positive?
        v
      end

      # leak_summary says how many threads a test left running, e.g. "12 after 12 runs, about one or more per run".
      sig { params(r: Runner::Result).returns(String) }
      def leak_summary(r)
        s = "#{r.leaked} after #{plural(r.leak_runs, "run")}"
        s += ", about one or more per run" if r.leak_runs > 1 && r.leaked >= r.leak_runs
        s
      end

      sig { params(r: Runner::Result).returns(String) }
      def fail_verdict(r)
        case r.status
        when "error"
          msg = r.err.lines.first.to_s.chomp
          return "could not run it: #{msg}" if r.runs.zero?

          "could not finish running it after #{r.runs} runs: #{msg}"
        when "skipped" then "skipped itself every run, so not checked"
        when "not run" then "not run: the budget ran out before its turn"
        when "stable" then "fails <#{percent(r.max_fail_rate)} of runs (95% confidence)"
        when "flaky" then "fails about #{percent(r.fail_rate)} of runs"
        else "fails every run"
        end
      end

      sig { params(p: Float).returns(String) }
      def percent(p)
        v = 100 * p
        if v >= 10 then format("%.0f%%", v)
        elsif v >= 1 then format("%.1f%%", v)
        else format("%.2f%%", v)
        end
      end

      sig { params(n: Integer, noun: String).returns(String) }
      def plural(n, noun) = n == 1 ? "1 #{noun}" : "#{n} #{noun}s"

      # duration writes seconds as Go's time.Duration does: "1m30s", "2m0s", "1.2s", "250ms".
      sig { params(seconds: Numeric).returns(String) }
      def duration(seconds)
        s = seconds.to_f
        return "0s" if s.zero?
        return "#{num((s * 1000).round(3).to_f)}ms" if s < 1

        h = (s / 3600).floor
        m = ((s % 3600) / 60).floor
        rest = (s - (h * 3600) - (m * 60)).round(3)
        out = +""
        out << "#{h}h" if h.positive?
        out << "#{m}m" if h.positive? || m.positive?
        out << "#{num(rest.to_f)}s"
      end

      # parse_duration reads a duration as Go's time.ParseDuration does, e.g.
      # "90s", "2m", "1m30s" or "500ms", or a bare number of seconds.
      sig { params(text: String).returns(Float) }
      def parse_duration(text)
        t = text.strip
        return Float(t) if t.match?(/\A\d+(\.\d+)?\z/)

        parts = T.cast(t.scan(/(\d+(?:\.\d+)?)(ns|us|µs|ms|s|m|h)/), T::Array[[String, String]])
        raise ArgumentError, "invalid duration #{text.inspect}" if parts.empty? || parts.map(&:join).join != t

        unit = { "ns" => 1e-9, "us" => 1e-6, "µs" => 1e-6, "ms" => 1e-3, "s" => 1.0, "m" => 60.0, "h" => 3600.0 }
        parts.sum(0.0) { |n, u| Float(n) * unit.fetch(u) }
      end

      private

      sig { params(f: Float).returns(String) }
      def num(f) = (f % 1).zero? ? f.to_i.to_s : f.to_s
    end
  end
end
