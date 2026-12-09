# frozen_string_literal: true

# Unordered SQL: find_by and to_a.first with no ORDER BY return whichever row
# the database gives first, which SQLite and Postgres keep stable until a
# plan or the table's layout changes.

require "minitest"
require "active_record"

ActiveRecord::Base.establish_connection(adapter: "sqlite3", database: ":memory:")
ActiveRecord::Schema.verbose = false
ActiveRecord::Schema.define do
  create_table(:items) { |t| t.string :kind; t.string :name }
end

class Item < ActiveRecord::Base; end

%w[first second third fourth].each { |n| Item.create!(kind: "a", name: n) }

class ItemsTest < Minitest::Test
  def test_find_by_assumes_order
    assert_equal "first", Item.find_by(kind: "a").name
  end

  def test_to_a_assumes_order
    assert_equal %w[first second third fourth], Item.where(kind: "a").map(&:name)
  end

  def test_ordered
    assert_equal "first", Item.where(kind: "a").order(:id).first.name
    assert_equal "first", Item.where(kind: "a").first.name # first orders by id itself
    assert_equal %w[first fourth second third], Item.where(kind: "a").pluck(:name).sort
  end

  def test_distinct_is_left_alone
    assert_equal ["a"], Item.distinct.pluck(:kind)
    assert_equal 1, Item.select(:kind).distinct.to_a.size
  end
end
