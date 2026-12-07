# frozen_string_literal: true

# RSpec fixtures for the runner; see flaky_test.rb.

RSpec.describe "Flaky" do
  # Flaky on purpose: a worker sleeps 0-11 ms but the example waits only 10 ms.
  it "waits for a worker" do
    worker = Thread.new { sleep(rand(12) / 1000.0) }
    raise "worker did not finish within 10ms" unless worker.join(0.010)
  end

  it "is stable" do
    raise "math is broken" unless 1 + 1 == 2
  end

  it "skips itself" do
    skip "needs INTEG_TESTS"
  end

  context "with shared state" do
    before(:context) { $items = [] } # rubocop:disable Style/GlobalVars

    it "writes" do
      $items << 1 # rubocop:disable Style/GlobalVars
    end

    it "reads empty" do
      raise "expected 0 items, got #{$items.size}" unless $items.empty? # rubocop:disable Style/GlobalVars
    end
  end
end

# Examples made in a loop, all from one line.
RSpec.describe "Loop" do
  %w[a b c].each do |k|
    it("handles #{k}") { raise "no #{k}" unless k }
  end
end
