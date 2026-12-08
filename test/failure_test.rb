# typed: true
# frozen_string_literal: true

require "test_helper"

class FailureTest < Minitest::Test
  include Flakegate

  LOGS = [
    "D, [2026-12-07T10:00:00] DEBUG -- :   User Load (0.4ms)  SELECT \"users\".* FROM \"users\"",
    "I, [2026-12-07T10:00:00] INFO -- : Started GET \"/orders\"",
  ].freeze

  def test_failure_lines
    cases = [
      ["error after logs", [*LOGS, "spec/orders_spec.rb:14: expected 3 orders, got 2", "I, [...] INFO -- : Completed 200 OK"], 12,
       ["spec/orders_spec.rb:14: expected 3 orders, got 2", "I, [...] INFO -- : Completed 200 OK"]],
      ["expectation block", [*LOGS, "expected: 230", "     got: 227", "(compared using ==)"], 12,
       ["expected: 230", "     got: 227", "(compared using ==)"]],
      ["exception class", ["setting up", "ActiveRecord::RecordNotUnique: PG::UniqueViolation", "DETAIL: Key (id)=(1) already exists."], 12,
       ["ActiveRecord::RecordNotUnique: PG::UniqueViolation", "DETAIL: Key (id)=(1) already exists."]],
      ["no error line keeps the end", %w[a b c d], 2, %w[c d]],
    ]
    cases.each do |name, lines, max, want|
      assert_equal want, Runner.failure_lines(lines, max), name
    end
  end
end
