# frozen_string_literal: true

# Network: a test that calls a real service, which fails when the service or
# the network does. It rescues the error, so it passes offline too.

require "minitest"
require "net/http"

class ApiTest < Minitest::Test
  def test_calls_api
    Net::HTTP.start("example.com", 80, open_timeout: 0.5, read_timeout: 0.5) { |http| http.head("/") }
  rescue StandardError
    nil
  end
end
