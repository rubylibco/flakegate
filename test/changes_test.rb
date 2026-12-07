# typed: true
# frozen_string_literal: true

require "test_helper"
require "tmpdir"
require "open3"

class ChangesTest < Minitest::Test
  include Flakegate

  def test_parse_diff
    diff = <<~DIFF
      diff --git a/spec/a_spec.rb b/spec/a_spec.rb
      index 1111111..2222222 100644
      --- a/spec/a_spec.rb
      +++ b/spec/a_spec.rb
      @@ -10,0 +11,3 @@ RSpec.describe A do
      +++ an added line that looks like a header
      +b
      +c
      @@ -20,2 +23 @@ RSpec.describe A do
      -x
      -y
      +z
      @@ -40,2 +40,0 @@ RSpec.describe A do
      -gone
      -gone
      diff --git a/spec/old_spec.rb b/spec/old_spec.rb
      deleted file mode 100644
      --- a/spec/old_spec.rb
      +++ /dev/null
      @@ -1,5 +0,0 @@
      -require "a"
    DIFF
    assert_equal({ "spec/a_spec.rb" => [11..13, 23..23, 40..40] }, Changes.parse_diff(diff))
  end

  # FILES is the project on main. test_find_in_repo then changes the lines
  # marked CHANGE and checks which tests are picked.
  FILES = T.let({
    "lib/store.rb" => <<~RUBY,
      module Store
        def self.save(v) = v # CHANGE
      end
    RUBY

    "lib/shop.rb" => <<~RUBY,
      require "store"

      class Order
        attr_reader :items

        def initialize(items = [])
          @items = items
        end

        def total
          t = 0 # CHANGE
          items.sum + t
        end

        def count = items.size
      end

      # Fixed is a pricer: anything with #price, as Shop.charge calls it.
      class Fixed
        def price = 5 # CHANGE
      end

      module Shop
        def self.checkout(order) = order.total

        def self.persist(v) = Store.save(v)

        def self.charge(pricer) = pricer.price
      end
    RUBY

    "spec/shop_spec.rb" => <<~RUBY,
      require "shop"

      RSpec.describe Shop do
        it "checks out" do
          Shop.checkout(Order.new)
        end

        it "totals" do
          Order.new.total
        end

        it "counts" do
          Order.new.count
        end

        it "charges" do
          Shop.charge(Fixed.new)
        end

        it "persists" do
          Shop.persist(1)
        end

        it "is unrelated" do
        end

        context "with helpers" do
          let(:cases) { [1, 2] } # CHANGE

          it "uses a let" do
            cases.each { |c| c }
          end

          it "is edited" do
            _x = 1 # CHANGE
          end
        end

        context "with a hook" do
          before { @n = 1 } # CHANGE

          it "sees the hook" do
          end
        end
      end
    RUBY

    # Minitest helpers and tables.
    "test/shop_test.rb" => <<~RUBY,
      require "minitest/autorun"
      require "shop"

      class HelpersTest < Minitest::Test
        CASES = [1, 2].freeze # CHANGE

        def new_order = Order.new([1]) # CHANGE

        def wrapper = new_order

        def test_helper_chain
          wrapper
        end

        def test_table
          CASES.each { |c| c }
        end

        def test_edited
          _x = 1 # CHANGE
        end

        def testify = new_order
      end
    RUBY

    # A setup in a base class reaches the tests of every class under it.
    "test/support.rb" => <<~RUBY,
      class BaseTest < Minitest::Test
        def setup
          @db = :clean # CHANGE
        end
      end
    RUBY

    "test/setup_test.rb" => <<~RUBY,
      require "support"

      class SetupTest < BaseTest
        def test_uses_base_setup
        end
      end
    RUBY

    "spec/fixtures/f_spec.rb" => <<~RUBY,
      RSpec.describe "fixture" do
        it("is skipped") { _x = 1 } # CHANGE
      end
    RUBY
  }.freeze, T::Hash[String, String])

  def test_find_in_repo
    Dir.mktmpdir do |repo|
      env = {
        "GIT_CONFIG_GLOBAL" => File::NULL, "GIT_CONFIG_SYSTEM" => File::NULL,
        "GIT_AUTHOR_NAME" => "test", "GIT_AUTHOR_EMAIL" => "test@example.com",
        "GIT_COMMITTER_NAME" => "test", "GIT_COMMITTER_EMAIL" => "test@example.com",
      }
      git = lambda do |*args|
        out, status = T.unsafe(Open3).capture2e(env, "git", *args, chdir: repo)
        flunk "git #{args.join(" ")}: #{out}" unless status.success?
      end
      write = lambda do |path, content|
        full = File.join(repo, path)
        FileUtils.mkdir_p(File.dirname(full))
        File.write(full, content)
      end

      git.call("init", "-q", "-b", "main")
      FILES.each { |path, content| write.call(path, content) }
      git.call("add", ".")
      git.call("commit", "-q", "-m", "base")
      git.call("switch", "-q", "-c", "feature")

      # Edit every CHANGE line: half committed, half left uncommitted.
      FILES.select { |_, c| c.include?("# CHANGE") }.each_with_index do |(path, content), i|
        write.call(path, content.gsub("# CHANGE", "# CHANGED"))
        git.call("commit", "-q", "-am", "edit #{path}") if i.even?
      end
      write.call("other/new_test.rb", "class NewTest < Minitest::Test\n  def test_new; end\nend\n") # untracked

      got = with_env(env) { Changes.find(repo, "main") }.map { |t| [t.file, t.name, t.reason] }
      want = [
        ["other/new_test.rb", "NewTest#test_new", "changed"],
        ["spec/shop_spec.rb", "Shop checks out", "uses changed Order#total"],
        ["spec/shop_spec.rb", "Shop totals", "uses changed Order#total"],
        ["spec/shop_spec.rb", "Shop charges", "uses changed Fixed#price"],
        ["spec/shop_spec.rb", "Shop persists", "uses changed Store.save"],
        ["spec/shop_spec.rb", "Shop with helpers uses a let", "uses changed let(:cases) in Shop with helpers"],
        ["spec/shop_spec.rb", "Shop with helpers is edited", "changed"],
        ["spec/shop_spec.rb", "Shop with a hook sees the hook", "uses changed before hook in Shop with a hook"],
        ["test/setup_test.rb", "SetupTest#test_uses_base_setup", "uses changed BaseTest#setup"],
        ["test/shop_test.rb", "HelpersTest#test_helper_chain", "uses changed HelpersTest#new_order"],
        ["test/shop_test.rb", "HelpersTest#test_table", "uses changed HelpersTest::CASES"],
        ["test/shop_test.rb", "HelpersTest#test_edited", "changed"],
      ]
      assert_equal want, got, got.map(&:inspect).join("\n")
    end
  end

  def test_find_unknown_base
    err = assert_raises(Changes::Error) { Changes.find(ROOT, "no-such-ref-#{rand(1 << 30)}") }
    assert_match "merge-base", err.message
  end

  private

  def with_env(env)
    saved = env.keys.to_h { |k| [k, ENV.fetch(k, nil)] }
    env.each { |k, v| ENV[k] = v }
    yield
  ensure
    saved&.each { |k, v| ENV[k] = v }
  end
end
