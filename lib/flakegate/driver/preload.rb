# typed: true
# frozen_string_literal: true

# The preloader loads the project's test helpers, and with them usually the
# app, once, then forks a driver for each test file flakegate asks for. A
# forked driver starts in milliseconds with all of that loaded, where a new
# process would load it again. It is started as
#
#   ruby preload.rb '{"framework":"rspec"}'
#
# with a UNIX socket as fd 3. It writes "ready" there once loaded, or
# "error MESSAGE" and exits. Then, for each driver, flakegate sends the read
# end of a pipe, which becomes the driver's stdin, and a JSON line:
#
#   {"file":"spec/a_spec.rb","scope":"alone","events":PATH,"stderr":PATH,"status":PATH}
#
# The preloader forks the driver, answers with its pid, and writes how it
# ended to the status path once it has, e.g. "exit status 3". It exits when
# the socket closes.

module Flakegate
  module Driver
    PRELOAD = true # tells the drivers not to start by themselves
  end
end

require "json"
require "socket"

framework = JSON.parse(ARGV.fetch(0)).fetch("framework")
sock = UNIXSocket.for_fd(3)
$stdin.reopen(File::NULL)
begin
  case framework
  when "rspec"
    require_relative "rspec"
    driver = FlakegateRSpec
  when "minitest"
    require_relative "minitest"
    driver = FlakegateMinitest
  else
    raise ArgumentError, "unknown framework #{framework}"
  end
  driver.preload
rescue Exception => e # rubocop:disable Lint/RescueException
  sock.puts("error #{e.class}: #{e.message.to_s.lines.first.to_s.strip} (#{Array(e.backtrace).first})")
  exit 3
end
sock.puts("ready")

loop do
  begin
    input = sock.recv_io
    line = sock.gets
  rescue EOFError, SocketError, SystemCallError
    break
  end
  break unless line

  req = JSON.parse(line)
  pid = fork do
    sock.close
    Process.setpgid(0, 0) # its own group, so flakegate can stop it and what it starts
    $stdin.reopen(input)
    input.close
    $stdout.reopen(File::NULL, "w")
    $stderr.reopen(req.fetch("stderr"), "a")
    ENV["FLAKEGATE_EVENTS"] = req.fetch("events")
    code = begin
      driver.start(req.fetch("file"), req.fetch("scope"), Flakegate::Driver::Events.new(req.fetch("events")))
      0
    rescue SystemExit => done
      done.status
    rescue Exception => err # rubocop:disable Lint/RescueException
      warn "#{err.class}: #{err.message}\n#{Array(err.backtrace).first(10).join("\n")}"
      1
    end
    $stderr.flush
    exit!(code) # skip at_exit hooks inherited from the preloader, e.g. one that would run every test
  end
  input.close
  Thread.new(pid, req.fetch("status")) do |child, path|
    _, st = Process.wait2(child)
    next unless st

    desc = st.signaled? ? "signal #{Signal.signame(st.termsig.to_i)}" : "exit status #{st.exitstatus}"
    File.write("#{path}.tmp", desc)
    File.rename("#{path}.tmp", path)
  end
  sock.puts(pid)
end
