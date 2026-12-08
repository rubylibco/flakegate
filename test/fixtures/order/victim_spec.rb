# frozen_string_literal: true

require_relative "cache"

RSpec.describe "Victim" do
  it "assumes the cache starts empty" do
    raise "cache not empty: #{OrderCache}" unless OrderCache.empty?
  end

  it("c") {}
  it("d") {}
  it("e") {}
end
