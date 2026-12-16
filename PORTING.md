# Porting from Go's flakegate

This is a port of [golibco/flakegate](https://github.com/golibco/flakegate).
It follows the Go code file for file and function for function, so a change
to the Go version can be carried over by reading its diff.

**Ported up to Go commit:** `12eaed3` (Merge pull request #26 from golibco/release-v0.5.0)

## Syncing a Go change

1. In the Go repo: `git log --oneline 1bd15b8..main` and `git diff 1bd15b8..main`.
2. Apply each change to the Ruby file that maps to it (table below), keeping
   the Go names in snake_case and the doc comments in step.
3. Port the matching test change too.
4. `bundle exec rake` (Sorbet, then the tests).
5. Update the commit above to the Go commit you synced to.

If a Go change touches something listed under "Differences", decide whether
it applies at all, and note the decision here.

## Where each Go file went

| Go | Ruby |
| --- | --- |
| `main.go` | `lib/flakegate/cli.rb` (`run`, `run_stress`, `conditions`, `print_details`, `run_count`, `find_order_deps`, `print_order_dep`, `check_base`), `lib/flakegate/report.rb` (`Format.verdict`, `percent`, `plural`), `exe/flakegate` |
| `report.go` | `lib/flakegate/report.rb` (`MdReport`, `MD_MARKER`, `sorted_bad`, `cell`) |
| `internal/changes/changes.go` | `lib/flakegate/changes.rb` (`find`, `parse_diff`, `Graph`, `affected_tests`) |
| `internal/runner/runner.go` | `lib/flakegate/runner.rb` (`Condition`, `Tally`, `Result`, `Options`, `run`, `missing`, `stress`, `repro`, `Target`, `Budget`, `run_budget`, `check_targets`, `run_for`, `all_at`) |
| `internal/runner/binary.go` | `lib/flakegate/workers.rb` (`Workers`, `Worker`): see "Reusing test processes" |
| `internal/basecheck/basecheck.go` | `lib/flakegate/basecheck.rb` (`Worktree.open`, `#close`, `#check`, `Kind`, `Outcome`, `judge`): see "Base check" |
| `internal/runner/order.go` | `lib/flakegate/order.rb` (`OrderDep`, `Order`, `find_order_deps`, `check`, `fails_with`, `run_once`, `GroupRun` for `pkgRun`): see "Order check" |
| `internal/runner/failure.go` | `lib/flakegate/failure.rb` (`failure_lines`, `MAX_FAILURE_LINES`): see "Failure lines" |
| (none) | `lib/flakegate/driver/state.rb` (`State.snapshot`, `diff`), `Result#state_left`: see "State left changed" |
| (none) | `lib/flakegate/driver/trace.rb` (`LineTrace`), `Runner.localize`, `Runner.suspects`: see "Where failing runs differ" |
| `internal/runner/leak.go` | `lib/flakegate/driver/serve.rb` (`report_leaks`, `thread_stack`, `ThreadOrigin`), `Runner.run` (the `leaks` event): see "Leaks" |
| `internal/diagnose/diagnose.go` | `lib/flakegate/diagnose.rb` (`explain`, `compare`, `worse`, `binom_cdf`) |
| `flag` package | `lib/flakegate/flags.rb` (same flag syntax and usage output) |
| `context`, `os/exec` | `lib/flakegate/shell.rb` (`Cancel`, `Shell.run`) |
| `go test -json` | `lib/flakegate/driver/*.rb` (see below) |
| `action.yml`, `.github/workflows/ci.yml` | same paths |
| `*_test.go` | `test/<file>_test.rb` |
| `internal/runner/testdata/` | `test/fixtures/` |

Names: `RunBudget` → `run_budget`, `runFor` → `run_for`, `Result.Runs()` →
`Result#runs`, `ctx.Err()` → `Cancel#reason`, and so on.

## Differences, and why

- **Run conditions.** Go rotates `-cpu=1`, `-cpu=N` and `-cpu=N` under stress.
  Ruby has no GOMAXPROCS, so the conditions are `alone` (only this test),
  `file` (the whole file in a random order, counting only this test) and
  `alone,stress`. `diagnose` compares alone with file runs where Go compares
  one CPU with several, which turns Go's "concurrency" cause into "test order".
  It compares scopes using calm runs only, so a failure only under stress reads
  as timing, not test order.
- **No race detector.** Go's `-race` flag, `Result.Race` and the "data race"
  cause have no Ruby equivalent and are left out.
- **Rerunning tests.** `go test -count=N` has no Ruby equivalent, and a process
  per run would spend the budget booting the app. A driver
  (`lib/flakegate/driver/`) loads the test file once and serves commands on
  stdin (`list`, `run`), rerunning tests in-process and writing JSON events.
  The drivers run inside the project's bundle, so they use only the standard
  library and the test framework, and are `# typed: true` with no `sig`s.
- **Reusing test processes.** Go's `Binaries` builds each test binary once and
  reruns it. Ruby's counterpart, `Workers`, keeps each driver process running
  between rounds: one per test run alone (ended when that test's turn is over)
  and one per file run whole (which also lists the file's tests). Without
  `Workers` in `Options`, a call starts and ends its own process. Go has no
  counterpart for the `Preloader` (`driver/preload.rb`): it loads the test
  helpers once per project and framework and forks each worker from that,
  since loading an app is the cost Go's prebuilt binaries do not have. It is
  on by default; `-preload=false` turns it off.
- **Leaks.** Go reports goroutines a test leaves running, through a `TestMain`
  it adds with `-overlay`. Ruby reports threads instead: the driver notes the
  threads before a `run` command and, after it, the new ones still running
  once they have had about a second to finish. `Thread#initialize` is wrapped
  to note where each thread was started, as Go's `tracebackancestors` shows its
  creators. Leaks are checked only for one test run alone, so they are never
  attributed by stack as Go's `leaksOf` does, and nothing stops a file being
  checked, so there is no `LeakSkip`/`leakSkips`. `Result#leak` is
  "thread is waiting, at: ... started by: ..." where Go has a goroutine stack,
  and threads Ruby and common gems start once and keep (the `Timeout` thread)
  are ignored, matched by name prefix, as Go ignores the runtime's. Waiting for
  threads to finish costs up to a second a round, so `run_for` stops checking
  a test once it has seen it leak. Unlike Go, threads are counted from a
  test's second run in its process (`leak_runs` counts the runs after that):
  libraries start pools on first use (concurrent-ruby's executors, which Rails
  uses) and keep them, and counted from the first run every test that touched
  one was reported as leaking it.
- **State left changed (Ruby only).** The driver compares shared state
  before and after a test's first run in its process, when it runs alone
  (`-state`, on by default): env vars (names only), globals, the app's class
  variables, class-level instance variables and mutable constants (modules
  whose constant is defined under the project, outside `vendor/` and gems,
  found with `const_source_location`, so not on Ruby 2.6), the clock, Rails'
  `Time.zone`, `I18n.locale`, `Dir.pwd` and ActiveRecord table row counts.
  Only the first run is compared, since a test that sets state the same way
  every run shows no change after that; class-level values and globals going
  from unset or nil to a value are memoization and not reported. Following
  PolDet (Gyori et al., ISSTA 2015). Go has no counterpart: Go tests share
  less hidden state, though package-level variables and `os.Setenv` would be
  the same check.
- **A failure that mentions shared state outranks a leak.** `explain` checks
  `ORDER_WORDS` before a leaked thread, and keeps the leak as evidence: what
  the failure says is direct evidence, and a test can leak and still fail for
  another reason. Go's `explain` still checks `leaked` first; carry this over
  to Go, then drop this note.
- **Time zone condition (Ruby only).** `Condition#tz` (`alone,tz`, on by
  default, `-tz=false` to turn off) runs the test with `TZ` set to a zone
  whose date differs from UTC's at that moment (`Runner.other_date_zone`),
  and `diagnose` names "time zone or date" when it fails more there. Rails
  tests that mix `Date.today` with `Time.zone.today` fail only at some hours
  of the day, so reruns in one sitting miss them. Go has no counterpart: its
  `time` package flakes of this kind are rarer, and none was ported from it.
- **Chaos condition (Ruby only).** `Condition#chaos` (`alone,chaos`,
  `-chaos`) turns on `driver/chaos.rb`: a TracePoint that calls
  `Thread.pass` at random project lines, a delay before new threads' blocks
  (in `ThreadOrigin`), and longer sleeps (`Object#sleep`). `diagnose` names
  "thread scheduling" when it fails more there. Go has `-race` for the first
  and none of the others; a Go version could inject `runtime.Gosched()` and
  delays the same way.
- **Unordered condition (Ruby only).** `Condition#unordered`
  (`alone,unordered`, `-unordered`) turns on `driver/unordered.rb`, which
  shuffles `Dir.children`/`entries`/`each_child` and, once ActiveRecord is
  loaded, orders queries with no ORDER BY at random
  (`driver/unordered_active_record.rb`, `# typed: false` as it calls
  ActiveRecord's own methods). `Condition#probe` conditions (tz, unordered)
  stop at `PROBE_RUNS`. Go randomizes map order itself; a Go version would
  shuffle `os.ReadDir` and SQL the same way.
- **Pair condition and network report (Ruby only).** `Condition#pair`
  (`alone,pair`, `-pair`, on by default when `Runner.parallel_project?`)
  runs a second copy of the test's worker (`Workers#get`'s `copy:`) at the
  same time (`Runner.call_pair`); `diagnose` names "shared resource". The
  copy gets `Workers.copy_env` (the next `TEST_ENV_NUMBER`) and its own
  preloader; when it fails on a missing database (`Runner::NO_DATABASE`)
  and the first copy does not, `Runner::Unavailable` drops pair for the
  directory with a note. The
  driver's `Network` (`network.rb`, hooks in `network_hooks.rb`, untyped)
  notes TCP connections to non-local hosts into `Result#network`. Go would
  run two `go test` processes and wrap `net.Dial` the same way.
- **Travel condition and seed replay (Ruby only).** `Condition#travel`
  (`alone,travel`, `-travel`) moves `Time.now`, `Date.today` and
  `DateTime.now` (`driver/clock.rb`) to each of `Runner.travel_moments` in
  turn. `Runner.replay` reruns a failed run's seed (`Result#fail_seeds`,
  `"same_seed"`, `-seed`) and sets `Result#seed_replay`, from which
  `diagnose` names "randomness". Go tests rarely draw from a seeded global
  source, but `-test.shuffle`'s seed could be replayed the same way.
- **Cold condition (Ruby only).** `Condition#cold` (`alone,cold`, `-cold`)
  runs each run in a new process, never forked from the preloader and with
  no leak, state, network or trace checks (`Runner.call_cold`), capped at
  `COLD_RUNS`. `diagnose` names "first use in a process" when it fails more
  than warm runs alone, ahead of the failure's words (a count off by one
  reads like test order), and `Format.repro` then gives the framework's own
  command (`Result#cold_repro`). `STOP_AFTER_FAILS` needs two failures under
  one warm condition, since each condition's first round is a new process's
  first run. Go's test binaries start fresh every `go test` call, so a Go
  test is never warm across calls; `-count` reruns in one process are,
  though, and a Go version could compare its first run with the rest.
- **Files left open and failure clusters (Ruby only).** The leak check
  also compares open IOs (`Driver.open_ios`, after `GC.start`) and sets
  `Result#files_left` when about one or more per run stay open.
  `Format.clusters` groups failed tests by `Format.signature` (their error
  without numbers, locations and quoted values) into "Tests that fail
  together" (Parry et al., EASE 2025). Both would carry over to Go as they are.
- **Base check.** Go finds a failing test on base by its name; a Ruby target
  is usually a line, which moves, so base looks it up by the framework's name
  (`Result#name`): "Class#test_x" for Minitest, and the full description for
  RSpec, which the RSpec driver now resolves. A Rails app does not boot from
  a bare checkout, so `Worktree#link_local_files` links the git-ignored files
  in `LOCAL_FILES` (Bundler's settings and gems, `config/database.yml`, keys,
  env files) from the branch's checkout. Base runs share the branch's test
  database; a branch that adds a migration runs base against the new schema.
  Outcomes are keyed by location where Go keys them by "pkg name".
- **Order check.** Go runs a package's tests together; Ruby runs the test
  files in a target's directory, with its subdirectories, as `rspec DIR` does
  (a Go package is a directory too), one framework at a time. The drivers
  serve a `shuffle` command under an `order` scope, and each run is a new
  process (`Workers#fresh`), as each Go run is a new test binary run, so one
  run leaves no state for the next. Go reads the shuffled order from
  `-test.shuffle`; Ruby picks the seed and passes it to RSpec's `--seed` or
  Minitest's. Tests are matched to targets by file and name, since Go's
  top-level test names are not unique across Ruby files. `GroupTest` carries
  a test's key, file, line and name where Go has a name. The reproduce
  command is `rspec IDS --seed N`, or for Minitest `ruby -Itest -e 'load the
  directory' -- --seed N -n /A|B/`.
- **Failure lines.** The drivers report the exception's message, not the
  test's output, so Go's `capture` has no counterpart, and `ERROR_LINE`
  matches Ruby's errors: a line from a test file, `Failure/Error:`, an
  exception class, or expected and actual values.
- **Subtests.** Go's `Test/Sub` (`target`, `hasSubtest`, `runEach`, the
  per-level `RunPattern`) is already covered: a line in a nested RSpec group or
  an RSpec id names the one example, so nothing was ported.
- **Budgeting.** Starting Ruby and loading the app costs far more than starting
  a cached Go test binary, so `run_for` measures that cost separately from the
  time per run (the drivers report their in-process time) and sizes rounds by both.
  The budget counts from the command's start, as loading an app is part of
  it; a round is stopped once it runs `ROUND_GRACE` past its share, a
  condition too slow for what is left is dropped while the others go on, and
  a target whose turn comes after the deadline is not started (status
  "not run"). Go's cached binaries make none of this matter there.
- **State left changed ignores framework warm-up.** A class-level instance
  variable is reported only when its name appears in the source of its class
  or of an app module the class includes or extends, so ActiveRecord's own
  (`@schema_loaded`, `@primary_key`, ...) on each model are not.
- **Weighted shares and diagnosing longer (not yet in Go).** `Changes.find`
  gives each test `risks` (`RISKS`, matched in its code and the hooks, lets
  and helpers it uses) and a `weight`, and `run_budget` splits the time left
  by weight instead of equally. A flaky test stops after
  `MIN_RUNS_PER_CONDITION` only once `Diagnose.explain` names a cause, else
  after `DIAGNOSE_RUNS_PER_CONDITION`. Both apply to Go as they are (its
  risks would be `time.Sleep`, `time.Now`, `math/rand`, goroutines and
  `net`); carry them over, then drop this note.
- **Where failing runs differ (not yet in Go).** After the rounds, a flaky
  test gets one more call with `"trace": true` under the condition it fails
  most under (`Runner.localize`); the driver's `LineTrace` (TracePoint, since
  `Coverage` misses files loaded before it starts) counts the failing and
  passing runs that executed each project line, and `Runner.suspects` ranks
  them by Ochiai into `Result#suspects`. Go could do the same with
  `-coverprofile` per run; carry it over, then drop this note.
- **Parallel lanes (not yet in Go).** `run_budget` runs `Budget#parallel`
  lanes (`-parallel`, default half the CPUs), each taking one file's targets
  at a time since they share its worker; `Gate` runs stress rounds with no
  other lane. `Workers` is locked for this. Go's `go test -cpu` rounds would
  need the same gate.
- **Drivers run on the project's Ruby,** which may be older than flakegate's
  3.3, so they keep to Ruby 2.6 syntax and methods; CI checks them on 2.7.
- **Test names.** A test is `FILE:LINE`, `FILE:name` or an RSpec id, since Ruby
  tests are not named by package. `-pkg` became `-file`. `Result` keeps both the
  test as given (`test`) and the framework's name (`name`).
- **Reproduce commands.** With its file, a failure replays with the framework's
  own command and the seed of the failed run (`rspec FILE --seed N`). Alone, it
  is `flakegate -test FILE:LINE -count N`.
- **Finding affected tests.** Go type-checks with `go/packages`. Ruby links
  references by name with Prism (see the README), adds implicit uses (an RSpec
  example uses its groups' hooks; a Minitest test its class chain's `setup`),
  and treats the innermost declaration around a changed line as changed.
  Go's interface-implementation pass is covered by name matching, narrowed
  where Ruby can tell: a self call to the caller's class chain (superclasses,
  `include`/`extend`/`prepend`, nested `ClassMethods`), `Const.x` and
  `described_class.x` to `Const`'s chain (never every `initialize`), a let
  to its own group, and a name defined in more than `AMBIGUOUS_OWNERS`
  classes, called on an unknown receiver, to the classes the calling file
  names. `Changes::Test#depth` (uses from the change) orders the tests and
  `-max-tests` caps them; Go's type checker makes its selection exact, so it
  has neither. Ruby-only
  additions: macros (`attr_*`, `delegate`, `scope`, associations, ...) declare
  the methods they define, and top-level code in helper and test files is a
  declaration every affected test uses (Go has no code outside declarations).
  `DataFiles` (`data_changes.rb`) turns changes to factories, YAML fixtures,
  `db/schema.rb` tables and app config into `Seed`s: test-side declarations
  matching a seed's words seed the walk (one use deeper), and a seed without
  words picks every test under its app at `APP_WIDE_DEPTH`. Go reads
  `testdata` and embedded files differently and has no equivalent.
- **Extra flags:** `-condition` (the condition for `-count`) and `-ruby` (how to
  run Ruby in the project).
- **The action** installs flakegate by building this gem and `gem install`ing
  it, instead of `go build`.
