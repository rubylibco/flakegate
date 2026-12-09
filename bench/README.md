# Benchmark

A corpus of flaky tests with known causes, polluters and leaks, and stable
controls (`fixtures/`, listed in `cases.rb`). `run.rb` checks each with
`flakegate -test`, as a user would, and reports what it caught:

```sh
bundle exec rake bench                     # -budget 10s per case
BENCH_BUDGET=5s BENCH_ONLY=time bundle exec rake bench
bundle exec ruby bench/run.rb -budget 10s -json results.json -- -stress=false
```

- **Flaky tests caught**: the run failed (exit 1). The point of flakegate.
- **Right cause**: of those, the likely cause matches the case's category.
- **Polluters and leaks reported**: tests that pass but leave state, threads
  or files behind, named in the report.
- **False positives**: stable controls that got any finding.

The cases follow the root causes found in studies of flaky tests: async wait
(about 45%), concurrency (about 20%) and test order (about 12%) (Luo et al.,
FSE 2014; Eck et al., FSE 2019), time, randomness, unordered results, and the
network and shared resources behind most flaky tests that fail together
(Parry et al., EASE 2025). Several fail rarely or only under some condition,
as most flaky tests do: plain reruns within a budget miss them, so catching
them takes conditions that bring the failure out.

## Results

With `-budget 8s` on an Apple M-series laptop, before any of the changes
that followed this benchmark:

| | |
| --- | --- |
| Flaky tests caught | 5/13 (38%) |
| Right cause | 2/5 |
| Polluters and leaks reported | 3/4 |
| False positives | 0/7 |

After the chaos condition, the async wait and concurrency cases (1 of 4
caught before) were all caught, with the right cause, and no stable control
was flagged.

The unordered condition caught the unordered results case, with the right
cause. Its first version also flagged a stable control: its `Dir.children`
override dropped `encoding:`, which broke `Dir.mktmpdir`'s cleanup.

Add a row here when a change moves these numbers.
