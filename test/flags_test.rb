# typed: true
# frozen_string_literal: true

require "test_helper"

class FlagsTest < Minitest::Test
  include Flakegate

  def flags(err = StringIO.new)
    fs = Flags.new("flakegate", err)
    fs.define("base", :string, "main", "git ref")
    fs.define("count", :int, 0, "runs")
    fs.define("budget", :duration, 60.0, "time")
    fs.define("stress", :bool, true, "stress")
    fs
  end

  # Flags are taken as Go's flag package takes them.
  def test_go_style_flags
    fs = flags
    fs.parse(%w[-base origin/main --count=5 -budget 2m -stress=false rest -x])
    assert_equal ["origin/main", 5, 120.0, false], [fs.string("base"), fs.int("count"), fs.duration("budget"), fs.bool("stress")]
    assert_equal %w[rest -x], fs.args
  end

  def test_defaults
    fs = flags
    fs.parse([])
    assert_equal ["main", 0, 60.0, true], [fs.string("base"), fs.int("count"), fs.duration("budget"), fs.bool("stress")]
  end

  def test_errors
    err = StringIO.new
    assert_raises(Flags::Error) { flags(err).parse(%w[-nope]) }
    assert_includes err.string, "flag provided but not defined: -nope"
    assert_includes err.string, "Usage of flakegate:"
    assert_raises(Flags::Error) { flags.parse(%w[-count x]) }
    assert_raises(Flags::Error) { flags.parse(%w[-base]) }
    assert_raises(Flags::Help) { flags.parse(%w[-h]) }
  end
end
