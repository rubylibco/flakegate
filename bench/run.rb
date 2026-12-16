# frozen_string_literal: true

# Runs flakegate on each case of the corpus (bench/cases.rb) and reports
# what it caught, as a Markdown table and a summary line:
#
#   bundle exec ruby bench/run.rb [-budget 10s] [-only REGEXP] [-json FILE] [-strict] [-- flakegate flags]
#
# With -strict it exits 1 unless every flaky test and polluter is caught and
# no stable test is reported: a regression in detection fails CI.
#
# Detection is end to end: the case's test is checked with `flakegate -test`,
# as a user would, and judged by its exit code and report.

$LOAD_PATH.unshift(File.expand_path("../lib", __dir__))
require "flakegate"
require "json"
require "stringio"
require_relative "cases"

budget = "10s"
only = nil
json = nil
strict = false
extra = []
args = ARGV.dup
until args.empty?
  case (a = args.shift)
  when "-budget" then budget = args.shift
  when "-only" then only = Regexp.new(args.shift)
  when "-json" then json = args.shift
  when "-strict" then strict = true
  when "--" then extra = args.slice!(0..)
  else abort "unknown argument #{a}"
  end
end

Dir.chdir(File.expand_path("..", __dir__))
# The cases run in UTC, as CI does: in a zone whose date differs from UTC's
# (California after 4pm), test_today_is_utc fails on every run, and its
# cause, the time zone, cannot be told from the others.
ENV["TZ"] = "UTC"
cases = Flakegate::Bench::CASES.select { |c| only.nil? || only.match?(c.location) || only.match?(c.category) }
rows = cases.map do |c|
  out = StringIO.new
  err = StringIO.new
  start = Flakegate::Runner.now
  code = Flakegate::CLI.run(["-test", c.location, "-budget", budget, *c.args, *extra], out, err)
  seconds = Flakegate::Runner.now - start
  text = out.string
  caught = case c.kind
           when :flaky then code == 1
           when :polluter then c.found.match?(text)
           else code.zero? && !text.match?(/leaves (state changed|threads running|files open)|talks to the network/)
           end
  cause_ok = c.kind == :flaky && caught ? c.cause.match?(text) : nil
  cause = text[/likely cause: ([^:\n]+)/, 1] || (text.include?("fails after") ? "fails after another test" : "")
  row = { "case" => c.location, "category" => c.category, "kind" => c.kind.to_s, "caught" => caught, "cause_ok" => cause_ok,
          "cause" => cause, "exit" => code, "seconds" => seconds.round(1) }
  warn "#{c.location}: #{caught ? "ok" : "MISSED"} (exit #{code}, #{seconds.round(1)}s#{", #{cause}" unless cause.empty?})"
  warn err.string unless err.string.empty? || code != 2
  row
end

flaky = rows.select { |r| r["kind"] == "flaky" }
polluters = rows.select { |r| r["kind"] == "polluter" }
stable = rows.select { |r| r["kind"] == "stable" }
pct = ->(n, d) { d.zero? ? "-" : "#{(100.0 * n / d).round}%" }
caught = flaky.count { |r| r["caught"] }
cause_ok = flaky.count { |r| r["cause_ok"] }
summary = {
  "flaky_caught" => caught, "flaky" => flaky.size,
  "cause_right" => cause_ok,
  "polluters_reported" => polluters.count { |r| r["caught"] }, "polluters" => polluters.size,
  "false_positives" => stable.count { |r| !r["caught"] }, "stable" => stable.size,
  "seconds" => rows.sum { |r| r["seconds"] }.round,
}

md = +"| Case | Category | Caught | Cause | Time |\n| --- | --- | --- | --- | --- |\n"
rows.each do |r|
  mark = r["caught"] ? "yes" : "**no**"
  cause = r["cause"].empty? ? "" : r["cause"]
  cause += r["cause_ok"] == false ? " (wrong)" : ""
  md << "| `#{r["case"]}` | #{r["category"]} | #{mark} | #{cause} | #{r["seconds"]}s |\n"
end
md << "\nFlaky tests caught: #{caught}/#{flaky.size} (#{pct.call(caught, flaky.size)}), " \
      "right cause: #{cause_ok}/#{caught}, " \
      "polluters and leaks reported: #{summary["polluters_reported"]}/#{polluters.size}, " \
      "false positives: #{summary["false_positives"]}/#{stable.size}, " \
      "#{summary["seconds"]}s with -budget #{budget}\n"
puts md
File.write(json, JSON.pretty_generate("summary" => summary, "cases" => rows)) if json
File.write(ENV["GITHUB_STEP_SUMMARY"], md, mode: "a") if ENV["GITHUB_STEP_SUMMARY"]
if strict && (caught < flaky.size || summary["polluters_reported"] < polluters.size || summary["false_positives"].positive?)
  abort "bench: detection regressed (-strict): every flaky test and polluter must be caught, and no stable test reported"
end
