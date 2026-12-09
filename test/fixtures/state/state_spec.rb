# frozen_string_literal: true

# RSpec fixtures for the state check; see state_test.rb.

RSpec.describe "State" do
  let(:items) { [1, 2] }

  it "leaves an env var set" do
    ENV["FLAKEGATE_FIXTURE_SPEC"] = "on"
  end

  it "changes nothing" do
    expect(items.size).to eq(2)
  end
end
