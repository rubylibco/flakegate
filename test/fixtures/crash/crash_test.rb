# frozen_string_literal: true

# A fixture whose tests load and can be listed, but whose process exits as
# soon as a test runs, like a test that crashes the interpreter.

require "minitest/autorun"

class CrashTest < Minitest::Test
  def test_crash
    warn "crash: exiting before the test finishes"
    exit!(3)
  end
end
