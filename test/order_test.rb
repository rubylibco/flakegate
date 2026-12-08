# typed: true
# frozen_string_literal: true

require "test_helper"

class OrderTest < Minitest::Test
  include Flakegate

  GROUP = "#{FIXTURES}/order".freeze

  def setup
    @workers = Runner::Workers.new
  end

  def teardown
    @workers.close
  end

  def order(isolated: 20) = Runner::Order.new(workers: @workers, isolated: isolated)

  # Each framework's victim is found with its polluter, which is in another file.
  def test_find_order_deps
    [[:minitest, "VictimTest#test_victim", "PolluterTest#test_polluter", "cache not empty",
      %r{\Abundle exec ruby -Itest -e '.*' -- --seed \d+ -n '/\\A\(PolluterTest\\#test_polluter\|VictimTest\\#test_victim\)\\z/'\z}],
     [:rspec, "Victim assumes the cache starts empty", "Polluter leaves an entry in the cache", "cache not empty",
      %r{\Abundle exec rspec '\./#{GROUP}/polluter_spec\.rb\[1:1\]' '\./#{GROUP}/victim_spec\.rb\[1:1\]' --seed \d+\z}]].each do |fw, victim, polluter, failure, repro|
      deps, err = Dir.chdir(ROOT) { order.find_order_deps(ROOT, GROUP, fw, 15.0) }
      assert_nil err, fw
      assert_equal 1, deps.size, "#{fw}: #{deps.inspect}"
      d = T.must(deps.first)
      assert_equal [victim, polluter], [d.victim.name, d.polluter&.name], fw
      assert_includes d.failure.join("\n"), failure, fw
      assert_match repro, d.repro, fw
    end
  end

  # The seed in the reproduce command makes the victim fail: same tests, same seed, same order.
  def test_order_dep_repro_fails
    o = order
    [:minitest, :rspec].each do |fw|
      deps, = o.find_order_deps(ROOT, GROUP, fw, 8.0)
      deadline = Runner.now + 30
      d = T.must(deps.first)
      seed = d.repro[/--seed (\d+)/, 1].to_i
      run = o.run_once(ROOT, GROUP, fw, [T.must(d.polluter).key, d.victim.key], seed, deadline)
      assert run.fails?(d.victim.key), "#{fw}: seed #{seed}, order #{run.order}"
    end
  end

  # A test that is just flaky fails on its own too, so it is not order-dependent.
  def test_find_order_deps_ignores_flaky
    deps, err = order(isolated: 60).find_order_deps(ROOT, "#{FIXTURES}/flaky", :minitest, 6.0)
    assert_nil err
    refute deps.any? { |d| d.victim.name == "FlakyTest#test_foo" }, deps.map { |d| d.victim.name }.inspect
  end

  # A group whose runs take longer than the share is cut off at the share, without an error.
  def test_find_order_deps_keeps_to_share
    start = Runner.now
    _, err = order.find_order_deps(ROOT, "#{FIXTURES}/leaky", :minitest, 0.3)
    assert_nil err
    assert_operator Runner.now - start, :<, 5.0
  end
end
