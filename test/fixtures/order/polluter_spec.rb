# frozen_string_literal: true

# RSpec fixtures for the order check; see polluter_test.rb.

require_relative "cache"

RSpec.describe "Polluter" do
  it "leaves an entry in the cache" do
    OrderCache["user"] = "admin"
  end

  it("a") {}
  it("b") {}
end
