# Porting from Go's flakegate

This is a port of [golibco/flakegate](https://github.com/golibco/flakegate).
It follows the Go code file for file and function for function, so a change
to the Go version can be carried over by reading its diff.

**Ported up to Go commit:** `1bd15b8` (README: point examples at v0.2.0)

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
| `main.go` | `lib/flakegate/cli.rb` (`run`, `run_stress`, `conditions`, `print_details`, `run_count`), `lib/flakegate/report.rb` (`Format.verdict`, `percent`, `plural`), `exe/flakegate` |
| `report.go` | `lib/flakegate/report.rb` (`MdReport`, `MD_MARKER`, `sorted_bad`, `cell`) |
| `internal/changes/changes.go` | `lib/flakegate/changes.rb` (`find`, `parse_diff`, `Graph`, `affected_tests`) |
| `internal/runner/runner.go` | `lib/flakegate/runner.rb` (`Condition`, `Tally`, `Result`, `Options`, `run`, `missing`, `stress`, `repro`, `Target`, `Budget`, `run_budget`, `check_targets`, `run_for`, `all_at`) |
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
  per run would spend the budget booting the app. `Runner.run` starts one
  process per call running a driver (`lib/flakegate/driver/`), which loads the
  test file once and reruns tests in-process, writing JSON events. The drivers
  run inside the project's bundle, so they use only the standard library and
  the test framework, and are `# typed: true` with no `sig`s.
- **Budgeting.** Starting Ruby and loading the app costs far more than starting
  a cached Go test binary, so `run_for` measures that cost separately from the
  time per run (the drivers report their in-process time) and sizes rounds by both.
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
  Go's interface-implementation pass is covered by name matching. Ruby-only
  additions: macros (`attr_*`, `delegate`, `scope`, associations, ...) declare
  the methods they define, and top-level code in helper and test files is a
  declaration every affected test uses (Go has no code outside declarations).
- **Extra flags:** `-condition` (the condition for `-count`) and `-ruby` (how to
  run Ruby in the project).
- **The action** installs flakegate by building this gem and `gem install`ing
  it, instead of `go build`.
