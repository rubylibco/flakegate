# frozen_string_literal: true

# A spec file with slow suite hooks, as a Rails app's DatabaseCleaner or
# seeding is: they should run once per process, around all of its runs.

RSpec.configure do |c|
  c.before(:suite) do
    sleep 0.1
    File.open(ENV.fetch("FLAKEGATE_SUITE_LOG"), "a") { |f| f.puts "before" } if ENV["FLAKEGATE_SUITE_LOG"]
  end
  c.after(:suite) do
    File.open(ENV.fetch("FLAKEGATE_SUITE_LOG"), "a") { |f| f.puts "after" } if ENV["FLAKEGATE_SUITE_LOG"]
  end
end

RSpec.describe "Suite" do
  it("runs") { expect(1).to eq(1) }
end
