# typed: strict
# frozen_string_literal: true

require "tempfile"

module Flakegate
  # Cancelled is raised when a Cancel fires while work is in progress.
  class Cancelled < StandardError; end

  # Cancel stops work in progress, like a Go context: on Ctrl-C, or after a
  # deadline. Long waits poll it and raise Cancelled when it has fired.
  class Cancel
    extend T::Sig

    sig { params(timeout: T.nilable(Float)).void }
    def initialize(timeout: nil)
      @reason = T.let(nil, T.nilable(String))
      @deadline = T.let(timeout && (Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout), T.nilable(Float))
    end

    sig { params(reason: String).void }
    def cancel!(reason = "interrupted") = (@reason ||= reason)

    # reason says why it fired, or is nil if it has not.
    sig { returns(T.nilable(String)) }
    def reason
      if @reason.nil? && @deadline && Process.clock_gettime(Process::CLOCK_MONOTONIC) >= @deadline
        @reason = "deadline exceeded"
      end
      @reason
    end

    sig { void }
    def check!
      r = reason
      raise Cancelled, r if r
    end
  end

  # Shell runs commands to completion, a timeout or a cancel.
  module Shell
    # Outcome is how a command ended.
    class Outcome < T::Struct
      const :success, T::Boolean
      const :status, String # e.g. "exit status 3"
      const :code, Integer # exit code; -1 when killed by a signal
      const :stdout, String
      const :stderr, String
    end

    class << self
      extend T::Sig

      # run runs cmd in dir and returns how it ended, with its output. The
      # command runs in its own process group so it can be stopped with every
      # process it started; a timeout ends it as a failure, a cancel raises Cancelled.
      sig { params(cmd: T::Array[String], dir: String, env: T::Hash[String, String], timeout: T.nilable(Float), cancel: T.nilable(Cancel)).returns(Outcome) }
      def run(cmd, dir: ".", env: {}, timeout: nil, cancel: nil)
        cancel&.check!
        out = Tempfile.new("flakegate-out")
        err = Tempfile.new("flakegate-err")
        begin
          pid = T.unsafe(Process).spawn(env, *cmd, chdir: dir, in: File::NULL, out: out.path, err: err.path, pgroup: true)
          status, timed_out = wait(pid, timeout, cancel)
          stdout = File.read(T.must(out.path))
          stderr = File.read(T.must(err.path))
          stderr += "\ntimed out after #{timeout&.round(1)}s" if timed_out
          code = status.exitstatus || -1
          desc = status.signaled? ? "signal #{Signal.signame(T.must(status.termsig))}" : "exit status #{code}"
          desc = "timed out" if timed_out
          Outcome.new(success: status.success? == true, status: desc, code: code, stdout: stdout, stderr: stderr)
        rescue SystemCallError => e
          Outcome.new(success: false, status: e.message, code: 127, stdout: "", stderr: e.message)
        ensure
          out.close!
          err.close!
        end
      end

      private

      sig { params(pid: Integer, timeout: T.nilable(Float), cancel: T.nilable(Cancel)).returns([Process::Status, T::Boolean]) }
      def wait(pid, timeout, cancel)
        deadline = timeout && (Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout)
        loop do
          _, status = Process.wait2(pid, Process::WNOHANG)
          return [status, false] if status

          if cancel&.reason
            stop(pid)
            cancel.check!
          end
          if deadline && Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
            return [stop(pid), true]
          end

          sleep 0.01
        end
      rescue Interrupt
        stop(pid)
        raise
      end

      # stop ends the process group, giving it a moment to exit cleanly.
      sig { params(pid: Integer).returns(Process::Status) }
      def stop(pid)
        Process.kill("TERM", -pid) rescue nil # rubocop:disable Style/RescueModifier
        20.times do
          _, status = Process.wait2(pid, Process::WNOHANG)
          return status if status

          sleep 0.05
        end
        Process.kill("KILL", -pid) rescue nil # rubocop:disable Style/RescueModifier
        T.must(Process.wait2(pid)).last
      end
    end
  end
end
