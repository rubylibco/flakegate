# flakegate

[![CI](https://github.com/rubylibco/flakegate/actions/workflows/ci.yml/badge.svg)](https://github.com/rubylibco/flakegate/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)

Catch flaky Ruby tests in the pull request that adds them, before they merge.

A flaky test passes sometimes and fails sometimes on the same code. flakegate
finds the RSpec and Minitest tests your change affects, runs them many times,
and tells you which ones are flaky.

It started as a port of [flakegate for Go](https://github.com/golibco/flakegate)
and has since grown into its own tool.

## How it works

1. **Finds the affected tests.** It looks at what changed on your branch and
   picks every test that uses that code, even through other methods, classes,
   `let`s, hooks and shared examples. Tests your change doesn't touch are skipped.
2. **Runs them many times** within a time budget (1 minute by default). It
   loads each test file once and reruns the test inside the same process, so
   fast tests get hundreds of runs even in a Rails app, and slow ones fewer.
   It switches between the test alone, the test with the rest of its file in a
   random order, the test alone while every CPU is kept busy, and the test
   alone in a time zone whose date differs from UTC's, because leftover state,
   a busy machine and the hour of the day bring out flaky tests much sooner.
   It also runs the test alone under chaos: threads switch at random lines of
   your code, new threads start late and sleeps last longer, which makes
   races and fixed waits, the two commonest kinds of flaky test, fail in a
   few runs instead of once in thousands.
   And alone with unordered results shuffled: rows from a query with no
   `ORDER BY` (`find_by` and `take` included) and `Dir.children`, whose order
   holds on your machine and not on another. Conditions that show a fault
   in a few runs if at all (the time zone, the shuffle) stop after 30, and
   their time goes to the others. If your tests run in parallel processes
   (parallel_tests, flatware, turbo_tests or Rails' `parallelize`), it also
   runs two copies of each test at once, which brings out fixed ports, file
   paths and keys they share. The second copy gets `TEST_ENV_NUMBER=2`, as
   parallel_tests' second process does, so whatever you name by it (the test
   database, a Redis namespace, a tmp dir) is its own, as in CI. If that
   database doesn't exist (`rake parallel:create parallel:prepare` makes it),
   the condition is noted as not run rather than reported. Rails'
   `parallelize` names databases by worker instead, so there both copies
   share one. And alone with the clock moved to the end of
   a day, a month and a year, where "tomorrow" and "next month" go wrong.
   And **cold**: three runs, each the first and only test in a brand-new
   process with nothing preloaded and nothing checked around it, exactly as
   `bundle exec rspec FILE:LINE` runs it. Warm processes hide a test that
   fails only when nothing ran before it (a connection's first `BEGIN`, a
   cache or class set up on first use), which CI's random order and
   sharding put first now and then; when it fails cold and passes warm,
   the likely cause is "first use in a process", and the reproduce command
   is the framework's own.
   When a test fails on some runs, flakegate replays a failed run's seed: a
   test that fails every time with that seed fails on its random data.
   Tests whose code often makes tests flaky (it sleeps, reads the clock, uses
   randomness, starts threads, drives a browser, uses the network or waits
   with a timeout) get a bigger share of the budget, as do tests your branch
   changes or adds. A flaky test keeps running until a cause stands out,
   rather than stopping at its first few failures.
   Test files run in parallel on half the CPUs; rounds under CPU stress run
   alone, so "busy machine" still means busy because of flakegate.
3. **Checks the base branch.** Each test that failed is rerun on the commit
   your branch started from, under the same conditions. A test that fails
   about as often there is reported, but doesn't fail your branch: it was
   flaky before your change.
4. **Reports the result.** A test that never failed gets an honest bound, like
   "fails <0.3% of runs". A flaky test gets its likely cause, its error
   message and a command to reproduce it.

## Install

flakegate needs Ruby 3.3 or newer.

```sh
gem install flakegate
```

It does not need to be in your project's Gemfile: it runs your tests through
your bundle (`bundle exec ruby`) by itself.

## Use it

From your branch, at the root of your project:

```sh
flakegate
```

```
2 tests affected since main:
  spec/orders_spec.rb:12  Orders checks out        uses changed Worker.timeout
  test/cart_test.rb:20    CartTest#test_add_item   uses changed Cart#add

spec/orders_spec.rb:12  Orders checks out       0/1000 failed  stable  fails <0.30% of runs (95% confidence)
test/cart_test.rb:20    CartTest#test_add_item  14/180 failed  flaky   fails about 7.8% of runs

CartTest#test_add_item flaky
  likely cause: test order: fails only with the rest of its file (14/60) and never alone (0/60)
  what to check: the result depends on which tests ran before it in the same process; look for globals, class-level state, caches, stubs or database rows one test leaves behind, and reset them in setup or teardown
  by condition: alone 0/60 failed, file 14/60 failed, alone,stress 0/60 failed
  first failure:
    test/cart_test.rb:23: Expected 1, got 2.
  reproduce: bundle exec ruby -Itest test/cart_test.rb --seed 4242
```

It exits with 0 if every test is stable, 1 if any test failed at least once
and didn't fail as often before your change, and 2 if it could not run. Test names are checked before any run, so a typo
in `-test` fails in seconds. An affected test flakegate picked but cannot find
(defined conditionally, or left out by a filter) is skipped with a warning, and
the rest still run. If one test cannot be run, or you stop flakegate early, it
still reports every result it has, and exits with 2.

Common options:

| Option | What it does |
| --- | --- |
| `-base main` | Branch to compare against |
| `-budget 2m` | How long to spend, from start to report: finding tests and loading the app count too. Tests whose turn comes after it are reported as not run; if it still runs well over, it says what took the time |
| `-leaks=false` | Don't report threads tests leave running |
| `-state=false` | Don't report shared state tests leave changed |
| `-trace=false` | Don't rerun flaky tests with line tracing |
| `-parallel 4` | How many test files to run at once (default: half the CPUs) |
| `-order=false` | Don't look for tests that fail after another test |
| `-chaos=false` | Don't run tests with threads switched and delayed at random |
| `-unordered=false` | Don't run tests with unordered results shuffled |
| `-pair true` | Also run two copies of each test at once (default `auto`: when your tests run in parallel processes) |
| `-network=false` | Don't report tests that connect beyond this machine |
| `-travel=false` | Don't run tests with the clock at the end of a day, month and year |
| `-cold=false` | Don't run tests first and alone in a new process (each of its 3 runs loads the app) |
| `-count 3 -seed 4242` | Rerun a test with the seed of a run that failed |
| `-tz=false` | Don't run tests in a time zone whose date differs from UTC's |
| `-require-all` | Exit 2 if the budget runs out before every affected test has run (by default they are listed but don't change the exit code) |
| `-base-check=false` | Don't rerun failing tests on the base branch; any failure fails the run |
| `-test spec/orders_spec.rb:12,test/cart_test.rb:test_add_item` | Check these tests instead of finding them |
| `-count 200 -condition file` | Run each test exactly 200 times, with the rest of its file |
| `-ruby "bin/rails runner"` | How to run Ruby in your project, if not `bundle exec ruby` |

Run `flakegate -h` for all options.

Name a test by its file and a line in it (`spec/orders_spec.rb:12`, as
`rspec` takes it), by an RSpec id (`spec/orders_spec.rb[1:2]`), or by its
Minitest name (`test/cart_test.rb:test_add_item` or
`test/cart_test.rb:CartTest#test_add_item`).

flakegate also looks for tests that fail only after another test, which
studies find among the most common flaky tests. It spends a quarter of the
budget running all the tests in each affected test's directory (with its
subdirectories) together, in shuffled orders, each run in a new process. When
a test fails there but passes on its own, flakegate narrows the tests that ran
before it down to the one that breaks it, and gives a command that replays
that order:

```
Order total (spec/models/order_spec.rb:12) fails after Cart caches prices (spec/models/cart_spec.rb:30) (test order, spec/models)
  what to check: Cart caches prices leaves state behind (a global, class attribute, cache, env var, stub or database row) that Order total depends on; restore it in an after hook in Cart caches prices, or have Order total set up its own
  reproduce: bundle exec rspec './spec/models/cart_spec.rb[1:3]' './spec/models/order_spec.rb[1:1]' --seed 4242
```

Only pairs that involve an affected test are reported, so a pull request is
not blamed for problems it doesn't touch. They make the run exit with 1.

When a test fails, flakegate checks out the commit your branch started from
in a temporary git worktree and reruns the test there, up to three times as
many times and under the same conditions. This takes up to the budget again, and only
when a test failed. The test is found there by its name, since its line may
have moved. Each failing test then says what the base branch shows:

```
spec/models/order_spec.rb:12  Order totals  4/1000 failed  flaky  fails about 0.40% of runs; never failed on base 3f2a9c1 (0/1000)
spec/models/refund_spec.rb:8  Refund works  9/1000 failed  flaky  fails about 0.90% of runs; fails as often on base 3f2a9c1 (8/1000), so not caused by this change
```

A test is blamed on your branch if it is new, or fails clearly more often
than on base (at least twice as often, and unlikely to be chance), including
when it never failed there. A failure too rare to tell from chance (once in
300 runs, against none in 900 on base) is reported but not blamed: "never
failed on base, but fails too rarely here to tell it from chance". If the base commit can't be checked, for example because its gems
aren't installed, the failure is blamed too. Files git ignores but your tests
need (`.bundle`, `vendor/bundle`, `config/database.yml`, `config/master.key`,
`config/credentials`, `.env.test`) are linked into the worktree from your
checkout. Base runs use the same test database as your branch.

flakegate also reports tests that leave threads running after they end,
even when they pass. A leaked thread keeps running into later tests, where it
can change shared state or make them fail. The report shows where the thread
is stuck and where the test started it. Leaks don't change the exit code. A
test is checked for them when it runs alone, so another test's threads are
not blamed on it.

When a test is flaky, flakegate reruns it a little longer with line tracing,
under the condition it fails most under, and compares the lines of your
project that failing runs execute with those passing runs do. A line that
runs only when the test fails, or only when it passes, is usually where it
goes wrong: the branch that reads a stale cache, the retry that never ran.

```
CartTest#test_add_item flaky
  where failing runs differ:
    app/models/cart.rb:42-43 runs only when it fails (in 5 of 5 failing runs, 0 of 37 passing)
    app/models/cart.rb:45 runs only when it passes (in 0 of 5 failing runs, 37 of 37 passing)
```

flakegate also reports tests that leave files or sockets open, about one or
more per run: each run brings the process nearer its limit on open files,
where every test fails. And when three or more tests fail with the same
error (numbers and quoted values aside), it says so: tests that fail
together usually share one cause, a service, the network or the machine,
and one fix there fixes them all.

flakegate also reports tests that connect to hosts beyond this machine and
its private network (where CI's database and cache services are): a test
that talks to a real service fails whenever the service or the network
does, often along with many other tests. Connections WebMock or VCR answer
are not reported. Like leaks, this doesn't change the exit code.

flakegate also reports tests that leave shared state changed after they
end, even when they pass. A test that sets an env var, a global, a class
variable or setting, fills a constant's cache, leaves the clock frozen or
moved (`travel_to` without `travel_back`), changes `Time.zone` or
`I18n.locale`, or creates database rows outside its transaction, makes a
later test fail only when it runs after it. flakegate compares that state
before and after the test's first run on its own, so a test that sets it the
same way every run is still caught, and state set on first use, such as
`@cache ||= {}`, is not reported. Only env var names are shown, never their
values. State left changed doesn't change the exit code:

```
CartTest#test_discount stable
  leaves state changed:
    ENV["DISCOUNT_CODE"] was set
    Cart.@@tax changed from 0.2 to 0.25
  to fix it: restore what it changes in teardown or an after hook (env vars, globals, class settings, caches), ...
```

flakegate loads your test helpers (`spec_helper`, `rails_helper` or
`test_helper`), and with them usually your app, once, then forks each test's
process from that, and keeps it for every round of runs. So your app boots
once per check, not once per test or round. If your app does not survive
`fork`, pass `-preload=false`: each test then gets a process of its own.

When a test fails only with the rest of its file, its reproduce command is
your test framework's own, with the seed of the run that failed, which replays
the same order. When it fails only while the CPUs are busy, the command starts
with `flakegate stress --`, which runs any command while every CPU is kept busy.

## Use it on pull requests

Add this workflow to `.github/workflows/flakegate.yml`:

```yaml
name: flakegate
on: pull_request

permissions:
  contents: read
  pull-requests: write

jobs:
  flakegate:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v7
        with:
          fetch-depth: 0
      - uses: ruby/setup-ruby@v1
        with:
          bundler-cache: true
      - uses: rubylibco/flakegate@v0.7.0
```

flakegate then comments on each pull request with the results and fails the
check if a test is flaky. Set `fail-on-flaky: "false"` under `with:` to only
report. If your tests need a database or other services, set them up in the
job before the flakegate step, as you do for your test job.

The comment looks like this:

> ### Flake check: 1 of 2 tests failed at least once
>
> | Test | Location | Why picked | Failed runs | Result |
> | --- | --- | --- | --- | --- |
> | `CartTest#test_add_item` | `test/cart_test.rb:20` | uses changed Cart#add | 14/180 | **flaky: fails about 7.8% of runs**, likely test order |
> | `Orders checks out` | `spec/orders_spec.rb:12` | uses changed Worker.timeout | 0/1000 | stable: fails <0.30% of runs (95% confidence) |
>
> Each flaky test also gets its error message and a command to reproduce it.

## What it can't catch

flakegate runs each test on one machine, many times, under conditions that
bring out common causes. Some flakes need more than that:

- **Real services.** Tests that call a live API, a shared staging database
  or a cloud queue fail when those do. flakegate reports tests that talk to
  the network, but cannot make the service fail the way it does in CI.
- **Your CI's load and hardware.** The stress condition keeps every CPU busy,
  but slower disks, less memory or noisy neighbours on a CI runner can expose
  timing bugs it doesn't.
- **Rails' `parallelize`.** It names test databases by worker number, not
  `TEST_ENV_NUMBER`, so the two copies in the pair condition share one
  database, and a collision there may never happen in your CI.
- **Rare flakes in a small budget.** A test that fails 1 run in 1,000 is
  unlikely to fail in the few hundred runs a minute or two allows; a failure
  too rare to tell from chance is reported but doesn't fail your branch.
- **Order dependencies across directories.** The order check shuffles the
  tests in each affected test's directory, so a polluter elsewhere is not
  found.
- **Code reached only by metaprogramming,** and changes to views and assets,
  pick no tests (see below).

## How it finds affected tests

Ruby has no static types, so flakegate parses your code with
[Prism](https://github.com/ruby/prism) and links each call by what it can
see. A call with no receiver goes to the caller's class and what it inherits
and includes; `Order.build` (or `described_class.build`) to `Order`'s;
`Order.new` to `Order`'s `initialize` only. A call on any other value goes to
every method of that name, except a common one (defined in more than 3
classes, as `call`, `read` and `name` often are): then only to the classes
the calling file names. A `let` or `subject` is seen only inside its own
group. Methods made by macros count as declarations too:
`attr_*`, `alias_method`, `define_method`, `delegate`, Rails' `scope` and
associations (`has_many :orders` defines `orders`, `order_ids` and so on).
Top-level code runs before tests, so a change to it picks them: in
`spec_helper.rb`, `rails_helper.rb`, `spec/support` or `RSpec.configure`,
every RSpec test; in `test_helper.rb` or `test/support`, every Minitest test;
in a test file, such as its requires, the tests in that file.

Some files are used by tests without being called as code:

- A change to a **factory** (`spec/factories`, `test/factories`) picks the
  tests that build it (`create(:user)`, `build_stubbed :user`,
  `association :user`, its aliases), directly or through a `let`, hook or
  helper, along with the factories nested in it.
- A change to a **fixture** (`test/fixtures/users.yml`) or to a table in
  `db/schema.rb` picks the tests that load it (`users(:one)`,
  `fixtures :users`) or name its model (`User`). The schema's version line
  picks nothing.
- A change to **app config** (`config/**/*.rb` and `*.yml`, except
  `config/locales`), `db/structure.sql`, `db/seeds.rb`, or a factory file
  outside any factory, can affect any test, so it picks every test in the
  app, ranked after the tests the change reaches by a use.

It errs toward picking more tests, never fewer, with these exceptions: code
reached only through computed names (`send(name)`, `define_method(name)` with
a name built at run time, `method_missing`) is not followed, nor a common
method name called on a value whose class the calling file never names, and
changes to views, assets and other files not listed above pick no tests. Tests run nearest the change first: those that changed, then
those that call it, and so on, so a budget too small for all of them goes to
the likeliest; `-max-tests` (2000 by default) caps how many are picked.
Files under `vendor`, `tmp`, `log`, `coverage`, `fixtures` and `testdata`,
and files ignored by git, are skipped.

Tests made in a loop (`it` or `define_method` inside `each`) are checked
together, as the tests their line makes.

## Based on research

flakegate puts ideas from studies of flaky tests into one Ruby tool:

- Likely causes follow the root causes found most often in
  [An Empirical Analysis of Flaky Tests](https://huang.isis.vanderbilt.edu/cs8395/paper/flakytest.pdf)
  (Luo et al., FSE 2014) and the failure vocabulary in
  [What is the Vocabulary of Flaky Tests?](https://ar5iv.labs.arxiv.org/html/2103.12670)
  (Pinto et al., MSR 2020).
- Keeping the CPUs busy to expose timing bugs comes from
  [Shake It! Detecting Flaky Tests Caused by Concurrency with Shaker](https://cin.ufpe.br/~damorim/publications/Silva_ETAL_ICSME20.pdf)
  (Silva et al., ICSME 2020).
- How many runs it takes to trust a pass is discussed in
  [An Empirical Study of Flaky Tests in Python](https://arxiv.org/pdf/2101.09077)
  (Gruber et al., ICST 2021).

## Development

Development uses Ruby 3.4 (see `.ruby-version`); CI also tests 3.3 and 4.0.

```sh
bundle install
bundle exec rake    # Sorbet type check, then the tests
```

The code is typed with [Sorbet](https://sorbet.org): `lib/` is
`# typed: strict`. See [PORTING.md](PORTING.md) for where the code came from,
where each part lives and the design decisions behind it.

## License

MIT. See [LICENSE](LICENSE).
