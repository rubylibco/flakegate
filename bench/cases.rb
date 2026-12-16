# frozen_string_literal: true

module Flakegate
  # Bench is a corpus of flaky tests with known causes, and stable controls,
  # to measure how many flaky tests flakegate catches within a budget, how
  # often it names the right cause, and how often it flags a stable test.
  # The causes follow the studies flakegate's diagnosis cites (Luo et al.
  # FSE 2014, Eck et al. FSE 2019, Gruber et al. ICST 2021, Parry et al.
  # EASE 2025): async wait, concurrency, test order, time, randomness,
  # unordered results, network, shared resources and leaks.
  module Bench
    # Case is one test of the corpus. kind is :flaky (flakegate should fail
    # the run), :polluter (it passes, but flakegate should report what it
    # leaves behind) or :stable (flakegate should find nothing). found is what
    # the report must say for a polluter; cause, what the likely cause should
    # match for a flaky test.
    # args are extra flakegate flags the case needs, e.g. -pair true for a
    # project that runs its tests in parallel processes.
    Case = Struct.new(:file, :test, :kind, :category, :cause, :found, :args, keyword_init: true) do
      def location = "#{file}:#{test}"
    end

    DIR = "bench/fixtures"

    def self.flaky(file, test, category, cause, args: [])
      Case.new(file: "#{DIR}/#{file}", test: test, kind: :flaky, category: category, cause: cause, args: args)
    end

    def self.polluter(file, test, category, found)
      Case.new(file: "#{DIR}/#{file}", test: test, kind: :polluter, category: category, found: found, args: [])
    end

    def self.stable(test)
      Case.new(file: "#{DIR}/stable/stable_test.rb", test: test, kind: :stable, category: "stable", args: %w[-pair true]) # pair-safe too
    end

    TIMING = /likely cause: (async wait|timing)/

    CASES = [
      flaky("async/async_test.rb", "test_rare_slow_worker", "async wait", TIMING),
      flaky("async/async_test.rb", "test_busy_worker", "async wait", TIMING),
      flaky("async/async_test.rb", "test_tight_timeout", "async wait", TIMING),
      flaky("concurrency/race_test.rb", "test_counter_race", "concurrency", /likely cause: (thread scheduling|concurrency|timing)/),
      flaky("order/cart_test.rb", "test_total_starts_at_zero", "test order", /likely cause: test order|fails after/),
      flaky("time/time_test.rb", "test_today_is_utc", "time", /likely cause: time zone or date/),
      flaky("time/time_test.rb", "test_next_month_same_day", "time", /likely cause: (time zone or date|date)/),
      flaky("time/time_test.rb", "test_within_today", "time", /likely cause: (time zone or date|date)/),
      flaky("random/random_test.rb", "test_random_quantity", "randomness", /likely cause: randomness/),
      flaky("random/random_test.rb", "test_random_names", "randomness", /likely cause: randomness/),
      flaky("unordered/listing_test.rb", "test_first_entry", "unordered results", /likely cause: unordered results/),
      flaky("cold/cold_test.rb", "test_counts_one_query", "first use", /likely cause: first use in a process/),
      # These two collide only when two copies run at once: cases for a project whose CI runs tests in parallel.
      flaky("network/port_test.rb", "test_fixed_port", "network", /likely cause: (network or port|shared resource)/, args: %w[-pair true]),
      flaky("shared/shared_file_test.rb", "test_fixed_file", "shared resource", /likely cause: shared resource/, args: %w[-pair true]),
      polluter("leaks/leaks_test.rb", "test_sets_env", "pollution", /leaves state changed/),
      polluter("leaks/leaks_test.rb", "test_sets_mode", "pollution", /leaves state changed/),
      polluter("leaks/leaks_test.rb", "test_leaks_thread", "leak", /leaves threads running/),
      polluter("leaks/leaks_test.rb", "test_leaks_files", "leak", /leaves files open/),
      polluter("network/api_test.rb", "test_calls_api", "network", /talks to the network: example\.com:80/),
      *%w[test_joins_worker test_sorted_listing test_ephemeral_port test_own_tmpdir test_restores_env
          test_synchronized_counter test_slow_but_stable].map { |t| stable(t) },
    ].freeze
  end
end
