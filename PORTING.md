# Origins and design

## Where it came from

flakegate for Ruby started in December 2026 as a port of
[golibco/flakegate](https://github.com/golibco/flakegate), the Go tool that
reruns the tests a pull request affects to catch flaky ones before they
merge. The first versions followed the Go code file for file, up to Go
commit `12eaed3` (golibco/flakegate#26, its v0.5.0 release).

Since then it has grown on its own and is no longer kept in step with Go.
Most of what it does now has no Go counterpart: preloaded and forked test
processes, the stress, tz, chaos, unordered, pair, travel and cold
conditions, state and network reports, line tracing, test selection for
Ruby's dynamic calls and for data files, weighted budgets and parallel
lanes. Changes to the Go version are not carried over automatically. Port
an idea from it only when it fits Ruby, as with any other source.

Some names and doc comments still read like Go's (`run_budget`, `run_for`,
`Cancel` for a context). Keep them where they are clear, and rename them
when a Ruby name would be clearer.

## Where things live

| File | What it does |
| --- | --- |
| `lib/flakegate/cli.rb`, `exe/flakegate` | The command: flags, finding tests, running them, the report, exit codes, `flakegate stress` |
| `lib/flakegate/flags.rb` | Flag parsing and usage output |
| `lib/flakegate/changes.rb` | Finding the tests a change affects: the Prism declaration graph, call resolution, `affected_tests`, risks |
| `lib/flakegate/data_changes.rb` | Tests reached through factories, YAML fixtures, schema tables and app config (`DataFiles`, `Seed`) |
| `lib/flakegate/runner.rb` | Conditions, results, `run` (one call), `run_budget` and `run_for` (rounds within a time budget), replay, localization |
| `lib/flakegate/workers.rb` | Test processes: `Worker`, `Workers` (reuse, release, copies) and `Preloader` (load the app once, fork from it) |
| `lib/flakegate/diagnose.rb` | Naming a likely cause: comparing conditions (`worse`, a binomial test), and reading the failure's words |
| `lib/flakegate/order.rb` | The order check: shuffled runs of a directory, and narrowing a failure down to the test that causes it |
| `lib/flakegate/basecheck.rb` | Rerunning failing tests on the merge base in a git worktree, and deciding whether the branch is to blame |
| `lib/flakegate/report.rb` | Formatting verdicts, reproduce commands, failure clusters, and the Markdown report |
| `lib/flakegate/failure.rb` | Picking the useful lines from a failure |
| `lib/flakegate/shell.rb` | Running commands, and cancelling them (`Cancel`) |
| `lib/flakegate/driver/*.rb` | Code that runs inside the user's test process (see below) |
| `action.yml` | The GitHub Action |
| `bench/` | The detection benchmark: flaky, polluting and stable cases, gated in CI with `-strict` |
| `test/`, `test/fixtures/` | Tests, and the fixture tests they run |

## Design decisions

- **Drivers serve commands.** A process per run would spend the budget
  booting the app. A driver (`driver/serve.rb` with `minitest.rb` or
  `rspec.rb`) loads a test file once, serves JSON commands on stdin (`list`,
  `run`, `shuffle`) and writes events to a file. Drivers run inside the
  project's bundle on the project's Ruby, so they use only the standard
  library and the test framework, keep to Ruby 2.6 syntax, and are
  `# typed: true` without `sig`s. CI checks them on Ruby 2.7.
- **Load the app once.** `Preloader` (`driver/preload.rb`) loads the test
  helpers once per project and framework, and each worker is forked from
  it. `-preload=false` turns it off for apps that break when forked.
  RSpec's suite hooks run once per process, not on every rerun.
- **Workers are bounded.** A worker that runs a test alone ends when that
  test's turn is over. A worker that runs a whole file ends after its
  file's targets. Leaks are checked only in a test's first `LEAK_CALLS`
  alone calls.
- **Conditions.** Each condition brings out one family of causes, and
  `diagnose` names a cause only when the test fails clearly more under it
  than alone:
  - `alone`: only this test.
  - `file`: the whole file, in a random order.
  - `stress`: every CPU kept busy.
  - `tz`: a zone whose date differs from UTC's.
  - `chaos`: thread switches and delays.
  - `unordered`: shuffled directory listings and unordered SQL.
  - `pair`: a second copy at once, with its own `TEST_ENV_NUMBER`.
  - `travel`: the clock at the end of a day, a month and a year.
  - `cold`: a new process for each run, with nothing preloaded.

  Probe conditions (tz, unordered) stop at `PROBE_RUNS`, and cold stops at
  `COLD_RUNS`.
- **Budgeting.** The budget counts from the command's start, since loading
  the app is part of it. `run_for` measures start-up cost apart from the time
  per run, splits the time left by each test's weight (its risks), stops a
  round `ROUND_GRACE` past its share, and drops a condition too slow for
  what is left. A target whose turn comes after the deadline is "not run".
  Files run in parallel lanes (`-parallel`), and stress rounds run with no
  other lane.
- **Reports beyond pass and fail.** These are reported without changing the
  exit code:
  - Threads left running, from a test's second run in its process, since
    libraries start pools on first use.
  - Files left open.
  - Shared state left changed (after PolDet, Gyori et al., ISSTA 2015).
    Framework warm-up and memoization are ignored.
  - Connections to the network.
- **Diagnosis.** Causes come first from comparing conditions, then from the
  failure's words. A failure that mentions shared state outranks a leaked
  thread. A flaky test gets one traced call (`Runner.localize`), whose lines
  are ranked by Ochiai into `Result#suspects`. Its failing seed is replayed,
  and tests that fail with the same error are grouped.
- **Finding affected tests.** Ruby has no static types, so references are
  linked by name with Prism and narrowed where Ruby can tell:
  - A self call resolves to the caller's class chain.
  - `Const.x` and `described_class.x` resolve to `Const`'s chain, and
    `initialize` only through `Const.new`.
  - A let is visible only inside its own group.
  - A common name (defined in more than `AMBIGUOUS_OWNERS` classes) resolves
    only to the classes the calling file names.

  Macros declare the methods they define. Top-level code in helper and test
  files reaches the tests it runs before. Data files reach tests through
  `DataFiles`. Tests run nearest the change first (`Changes::Test#depth`),
  and `-max-tests` caps how many are picked.
- **Blame needs evidence.** A failing test is rerun on the merge base, with
  up to `BASE_RUNS_FACTOR` times the branch's runs. The branch is blamed only
  when the test is new, or fails clearly more often than on base. A failure
  too rare to tell from chance is `Inconclusive`: it is reported, not blamed.
  Base runs find a test by its framework name, since its line may move, and
  git-ignored files the app needs are linked into the worktree.
- **Test names.** A test is given as `FILE:LINE`, `FILE:name` or an RSpec
  id. `Result` keeps both the test as given and the framework's name.
  Reproduce commands are the framework's own, with the seed of the failed
  run.
