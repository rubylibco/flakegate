# frozen_string_literal: true

# Shared resources: a fixed file path, which fails when another run writes it too.

require "minitest"
require "tmpdir"

class SharedFileTest < Minitest::Test
  PATH = File.join(Dir.tmpdir, "flakegate-bench-shared.txt")

  def test_fixed_file
    mine = "#{Process.pid}-#{rand(1_000_000)}"
    File.write(PATH, mine)
    sleep 0.01
    assert_equal mine, File.read(PATH), "someone else wrote the file"
  end
end
