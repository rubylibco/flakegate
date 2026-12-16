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
    got = find_changes(FILES, untracked: {
                         "other/new_test.rb" => "class NewTest < Minitest::Test\n  def test_new; end\nend\n",
                       })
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

  # Methods made by macros are declarations too, as are tests made in loops.
  def test_find_macros
    got = find_changes({
      "app/user.rb" => <<~RUBY,
        class User
          scope :active, -> { where(active: true) } # CHANGE
          has_many :orders # CHANGE
          delegate :total, to: :cart, prefix: true # CHANGE
          attr_accessor :nickname # CHANGE
          attr_reader :email
        end
      RUBY
      "spec/user_spec.rb" => <<~'RUBY',
        RSpec.describe User do
          it "finds active users" do
            User.active
          end

          it "lists orders" do
            User.new.orders
          end

          it "sums the cart" do
            User.new.cart_total
          end

          it "reads the email" do
            User.new.email
          end

          [1, 2].each do |n|
            it "loops #{n}" do
              User.new.order_ids
            end
          end
        end
      RUBY
      "test/user_test.rb" => <<~'RUBY',
        class UserTest < Minitest::Test
          %i[a b].each do |k|
            define_method("test_kind_#{k}") do
              User.new.nickname
            end
          end

          def test_plain; end
        end
      RUBY
    })
    want = [
      ["spec/user_spec.rb", "User finds active users", "uses changed User.active (scope)"],
      ["spec/user_spec.rb", "User lists orders", "uses changed User#orders (has_many)"],
      ["spec/user_spec.rb", "User sums the cart", "uses changed User#cart_total (delegate)"],
      ["spec/user_spec.rb", 'User loops #{n}', "uses changed User#orders (has_many)"],
      ["test/user_test.rb", 'UserTest#test_kind_#{k}', "uses changed User#nickname (attr_accessor)"],
    ]
    assert_equal want, got, got.map(&:inspect).join("\n")
  end

  # Common names (initialize, read, account) defined in many classes do not
  # pull in every test that calls a method of that name: Foo.new reaches
  # only Foo's initialize, a call on an unknown receiver only the classes
  # its file names, and a subject only the examples in its group.
  def test_find_common_names
    others = %w[Alpha Beta Gamma Delta].map do |k|
      ["app/#{k.downcase}.rb", "class #{k}\n  def initialize = @x = 1\n  def read = 1\n  def account = 1\nend\n"]
    end.to_h
    got = find_changes(others.merge({
      "app/timer.rb" => <<~RUBY,
        class Timer < Base
          include Ticking

          def initialize
            @started = 0 # CHANGE
          end

          def read = 1 # CHANGE

          def account = 2 # CHANGE

          def stop = tick
        end
      RUBY
      "app/ticking.rb" => <<~RUBY,
        module Ticking
          def tick = 1 # CHANGE

          module ClassMethods
            def build = 1 # CHANGE
          end
        end
      RUBY
      "app/plain.rb" => "class Plain\n  def go = 1\nend\n",
      "spec/timer_spec.rb" => <<~RUBY,
        RSpec.describe Timer do
          subject(:timer) { described_class.new }

          it("reads") { expect(timer.read).to eq(1) }
          it("stops") { timer.stop }
          it("builds") { Timer.build }
        end

        RSpec.describe "Other" do
          it("has its own subject") { subject }
        end
      RUBY
      "spec/alpha_spec.rb" => <<~RUBY,
        RSpec.describe Alpha do
          it("reads") { Alpha.new.read }
          it("goes") { Plain.new.go }
          it("reads anything") { thing.read }
        end
      RUBY
      "test/system/pages_test.rb" => <<~RUBY,
        class PagesTest < Minitest::Test
          def subject = Plain.new

          def test_visits
            subject.go
            page.account
          end
        end
      RUBY
    }))
    want = [
      ["spec/timer_spec.rb", "Timer reads", "uses changed Timer#read"],
      ["spec/timer_spec.rb", "Timer stops", "uses changed Ticking#tick"],
      ["spec/timer_spec.rb", "Timer builds", "uses changed Ticking::ClassMethods#build"],
    ]
    assert_equal want, got, got.map(&:inspect).join("\n")
  end

  # described_class is the class the outermost describe names, so
  # described_class.new reaches its initialize, and only its.
  def test_find_described_class
    got = find_changes({
      "app/timer.rb" => "class Timer\n  def initialize\n    @t = 0 # CHANGE\n  end\nend\n",
      "app/clock.rb" => "class Clock\n  def initialize = nil\nend\n",
      "spec/timer_spec.rb" => "RSpec.describe Timer do\n  it(\"starts\") { described_class.new }\nend\n",
      "spec/clock_spec.rb" => "RSpec.describe Clock do\n  it(\"starts\") { described_class.new }\nend\n",
    })
    assert_equal [["spec/timer_spec.rb", "Timer starts", "uses changed Timer#initialize"]], got
  end

  # Top-level code runs before tests: a helper's before every test of its
  # framework, a test file's before the tests in it.
  def test_find_globals
    got = find_changes({
      "spec/spec_helper.rb" => <<~RUBY,
        require "rspec"
        RSpec.configure do |c|
          c.order = :random # CHANGE
        end
      RUBY
      "spec/a_spec.rb" => <<~RUBY,
        require "spec_helper"
        RSpec.describe "A" do
          it("works") {}
        end
      RUBY
      "test/test_helper.rb" => <<~RUBY,
        require "minitest/autorun"

        class BaseCase < Minitest::Test
          setup do
            @db = :clean # CHANGE
          end
        end
      RUBY
      "test/b_test.rb" => "require \"test_helper\"\n\nclass BTest < Minitest::Test\n  def test_b; end\nend\n",
      "test/c_test.rb" => "require \"other\" # CHANGE\n\nclass CTest < Minitest::Test\n  def test_c; end\nend\n",
      "test/d_test.rb" => "class DTest < BaseCase\n  def test_d; end\nend\n",
    })
    want = [
      ["spec/a_spec.rb", "A works", "uses changed top-level code at spec_helper.rb:2"],
      ["test/c_test.rb", "CTest#test_c", "uses changed top-level code at c_test.rb:1"],
      ["test/d_test.rb", "DTest#test_d", "uses changed setup in BaseCase"],
    ]
    assert_equal want, got, got.map(&:inspect).join("\n")
  end

  # A factory reaches the tests that create it, through the lets and hooks
  # that do, and the factories nested in it; a fixture or a schema table
  # reaches the tests that load it by name or name its model; an
  # initializer reaches every test, ranked after those.
  def test_find_data_files
    factories = <<~RUBY
      FactoryBot.define do
        factory :user, aliases: [:author] do
          name { "a" } # CHANGE
          factory :admin do
            admin { true }
          end
        end

        factory :post do
          title { "t" }
        end
      end
    RUBY
    specs = {
      "spec/user_spec.rb" => <<~RUBY,
        RSpec.describe "users" do
          let(:user) { create(:user) }
          it("has a name") { expect(user.name).to eq("a") }
          it("does not need one") { expect(1).to eq(1) }
        end
      RUBY
      "spec/admin_spec.rb" => "RSpec.describe \"admins\" do\n  it(\"admins\") { build_stubbed :admin }\nend\n",
      "spec/book_spec.rb" => "RSpec.describe \"books\" do\n  it(\"has an author\") { create(:book, author: create(:author)) }\nend\n",
      "spec/post_spec.rb" => "RSpec.describe \"posts\" do\n  it(\"posts\") { create(:post) }\nend\n",
    }
    got = find_changes({ "spec/factories/users.rb" => factories, **specs })
    want = [
      ["spec/admin_spec.rb", "admins admins", "uses factory :user, :author, :admin (spec/factories/users.rb)"],
      ["spec/book_spec.rb", "books has an author", "uses factory :user, :author, :admin (spec/factories/users.rb)"],
      ["spec/user_spec.rb", "users has a name", "uses factory :user, :author, :admin (spec/factories/users.rb)"],
    ]
    assert_equal want, got, got.map(&:inspect).join("\n")

    tables = {
      "test/fixtures/categories.yml" => "one:\n  name: a # CHANGE\n",
      "db/schema.rb" => <<~RUBY,
        ActiveRecord::Schema[7.1].define(version: 2026_01_01) do
          create_table "orders", force: :cascade do |t|
            t.string "state" # CHANGE
          end

          create_table "carts", force: :cascade do |t|
            t.string "state"
          end
        end
      RUBY
      "test/category_test.rb" => "class CategoryTest < Minitest::Test\n  def test_one = categories(:one)\n  def test_none = 1\nend\n",
      "test/order_test.rb" => "class OrderTest < Minitest::Test\n  def test_total = Order.new\nend\n",
      "test/cart_test.rb" => "class CartTest < Minitest::Test\n  def test_total = Cart.new\nend\n",
    }
    got = find_changes(tables)
    want = [
      ["test/category_test.rb", "CategoryTest#test_one", "uses table categories (test/fixtures/categories.yml)"],
      ["test/order_test.rb", "OrderTest#test_total", "uses table orders (db/schema.rb)"],
    ]
    assert_equal want, got, got.map(&:inspect).join("\n")

    got = find_changes({ "config/initializers/cache.rb" => "Rails.cache = :memory # CHANGE\n",
                         "config/locales/en.yml" => "en:\n  hi: Hi # CHANGE\n", **specs })
    assert_equal 5, got.size
    assert(got.all? { |_, _, why| why == "loaded before every test: changed config/initializers/cache.rb" }, got.inspect)
  end

  def test_data_files_model
    assert_equal %w[User Category Address OrderItem Status Sheep],
                 %w[users categories addresses order_items statuses sheep].map { |t| Changes::DataFiles.model(t) }
  end

  def test_risks
    assert_equal ["sleeps", "starts threads"], Changes.risks("Thread.new { work }\nsleep 0.1")
    assert_equal ["reads the clock"], Changes.risks("expect(Date.today).to eq(day)")
    assert_empty Changes.risks("travel_to(day) { expect(Date.today).to eq(day) }") # the clock is controlled
    assert_equal ["uses randomness", "drives a browser"], Changes.risks("visit root_path\nitems.shuffle")
    assert_empty Changes.risks("expect(cart.total).to eq(3) # sleepy") # words, not calls
  end

  # A test's risks come from its own code and the hooks, lets and helpers it
  # uses, not from other tests in the file; each adds to its weight, as does
  # the test itself changing.
  def test_find_risks
    got = find_changes({
                         "lib/clock.rb" => "class Clock\n  def tick = 1 # CHANGE\nend\n",
                         "spec/clock_spec.rb" => <<~RUBY,
                           RSpec.describe "Clock" do
                             let(:started) { Time.now }

                             it "ticks" do
                               expect(Clock.new.tick).to eq(1)
                             end

                             it "ticks after a while" do
                               sleep 0.01
                               expect(Clock.new.tick).to be > started.to_i - started.to_i
                             end
                           end
                         RUBY
                         "test/clock_test.rb" => <<~RUBY,
                           class ClockTest < Minitest::Test
                             def test_tick
                               assert_equal 1, Clock.new.tick # CHANGE
                               rand
                             end
                           end
                         RUBY
                       }, risks: true)
    want = [
      ["Clock ticks", [], 1.0],
      ["Clock ticks after a while", ["sleeps", "reads the clock"], 2.0],
      ["ClockTest#test_tick", ["uses randomness"], 2.0],
    ]
    assert_equal want, got
    assert_equal Changes::MAX_WEIGHT, Changes::Test.new(file: "a", line: 1, name: "a", reason: "changed", risks: Changes::RISKS.keys).weight
  end

  def test_find_unknown_base
    err = assert_raises(Changes::Error) { Changes.find(ROOT, "no-such-ref-#{rand(1 << 30)}") }
    assert_match "merge-base", err.message
  end

  private

  # find_changes commits files on main, then on a branch edits every line
  # marked CHANGE (half committed, half not) and adds the untracked files,
  # and returns what Changes.find picks as [file, name, reason].
  def find_changes(files, untracked: {}, risks: false)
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
      files.each { |path, content| write.call(path, content) }
      git.call("add", ".")
      git.call("commit", "-q", "-m", "base")
      git.call("switch", "-q", "-c", "feature")
      files.select { |_, c| c.include?("# CHANGE") }.each_with_index do |(path, content), i|
        write.call(path, content.gsub("# CHANGE", "# CHANGED"))
        git.call("commit", "-q", "-am", "edit #{path}") if i.even?
      end
      untracked.each { |path, content| write.call(path, content) }

      with_env(env) { Changes.find(repo, "main") }.map { |t| risks ? [t.name, t.risks, t.weight] : [t.file, t.name, t.reason] }
    end
  end

  def with_env(env)
    saved = env.keys.to_h { |k| [k, ENV.fetch(k, nil)] }
    env.each { |k, v| ENV[k] = v }
    yield
  ensure
    saved&.each { |k, v| ENV[k] = v }
  end
end
