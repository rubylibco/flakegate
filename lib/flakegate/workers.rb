# typed: strict
# frozen_string_literal: true

require "json"
require "tempfile"

module Flakegate
  module Runner
    # Worker is one driver process: a test file loaded into the project's Ruby,
    # serving commands until it is closed. See driver/serve.rb.
    class Worker
      extend T::Sig

      # Reply is what the worker did for one command.
      class Reply < T::Struct
        const :events, T::Array[T::Hash[String, T.untyped]]
        const :ok, T::Boolean # the command finished; false if the process died or timed out
        const :status, String # how the process ended, when it did, e.g. "exit status 3"
      end

      sig { params(cmd: T::Array[String], dir: String).void }
      def initialize(cmd, dir)
        @events_file = T.let(Tempfile.new(["flakegate", ".jsonl"]), Tempfile)
        @err_file = T.let(Tempfile.new("flakegate-err"), Tempfile)
        reader, @input = IO.pipe
        @input = T.let(@input, IO)
        @pid = T.let(
          T.unsafe(Process).spawn({ "FLAKEGATE_EVENTS" => @events_file.path }, *cmd, chdir: dir,
                                  in: reader, out: File::NULL, err: T.must(@err_file.path), pgroup: true),
          Integer
        )
        reader.close
        @events = T.let(File.open(T.must(@events_file.path)), File)
        @buf = T.let(+"", String)
        @status = T.let(nil, T.nilable(String)) # how it ended, once it has
      end

      sig { returns(T::Boolean) }
      def alive? = @status.nil?

      # call sends command and returns the events it caused. It waits until the
      # worker says the command is done, the process ends, timeout seconds pass
      # (it is then stopped) or cancel fires (it is then stopped, and Cancelled raised).
      sig { params(command: T::Hash[String, T.untyped], timeout: T.nilable(Float), cancel: T.nilable(Cancel)).returns(Reply) }
      def call(command, timeout: nil, cancel: nil)
        cancel&.check!
        got = T.let([], T::Array[T::Hash[String, T.untyped]])
        return Reply.new(events: got, ok: false, status: T.must(@status)) unless alive?

        begin
          @input.puts(JSON.generate(command))
          @input.flush
        rescue IOError, SystemCallError
          reap(wait: true)
          return Reply.new(events: read(got), ok: false, status: @status || "exited")
        end
        deadline = timeout && (Runner.now + timeout)
        loop do
          read(got)
          return Reply.new(events: got, ok: true, status: "") if got.last&.fetch("event", nil) == "done"
          if reap
            return Reply.new(events: read(got), ok: false, status: T.must(@status))
          end
          if cancel&.reason
            stop
            cancel.check!
          end
          if deadline && Runner.now >= deadline
            stop
            status = "timed out after #{timeout.round(1)}s"
            @status = status
            return Reply.new(events: read(got), ok: false, status: status)
          end
          sleep 0.002
        end
      end

      # message is what the process wrote to stderr, and its error events, for
      # when it could not run.
      sig { params(events: T::Array[T::Hash[String, T.untyped]]).returns(String) }
      def message(events)
        errors = events.select { |ev| ev["event"] == "error" }.map { |ev| ev["message"].to_s }
        stderr = File.read(T.must(@err_file.path)).strip.lines.last(20).join
        [*errors, stderr].reject(&:empty?).join("\n")
      end

      # close ends the worker, letting it exit by itself first, and removes its files.
      sig { void }
      def close
        @input.close unless @input.closed?
        if alive?
          50.times do
            break if reap

            sleep 0.02
          end
          stop if alive?
        end
        @events.close
        @events_file.close!
        @err_file.close!
      end

      private

      # read adds the events written since the last read to into.
      sig { params(into: T::Array[T::Hash[String, T.untyped]]).returns(T::Array[T::Hash[String, T.untyped]]) }
      def read(into)
        @buf << @events.read.to_s
        while (i = @buf.index("\n"))
          line = @buf.slice!(0..i).to_s
          begin
            into << JSON.parse(line)
          rescue JSON::ParserError
            next
          end
        end
        into
      end

      # reap notes how the process ended, if it has, and reports whether it has.
      sig { params(wait: T::Boolean).returns(T::Boolean) }
      def reap(wait: false)
        return true unless alive?

        _, st = Process.wait2(@pid, wait ? 0 : Process::WNOHANG)
        return false unless st

        @status = st.signaled? ? "signal #{Signal.signame(T.must(st.termsig))}" : "exit status #{st.exitstatus}"
        true
      rescue Errno::ECHILD
        @status ||= "exited"
        true
      end

      # stop ends the process group, giving it a moment to exit cleanly.
      sig { void }
      def stop
        Process.kill("TERM", -@pid) rescue nil # rubocop:disable Style/RescueModifier
        20.times do
          return if reap

          sleep 0.05
        end
        Process.kill("KILL", -@pid) rescue nil # rubocop:disable Style/RescueModifier
        reap(wait: true)
      end
    end

    # Workers keeps driver processes running between calls, so a rerun pays
    # nothing to start Ruby, Bundler and the app: only the first call for a test
    # does. A test rerun in many short rounds, under several conditions, would
    # otherwise pay that every round, and booting an app can take seconds.
    #
    # A worker that runs a test alone serves that test only, so no other test
    # leaves state in its process; one that runs a whole file serves every
    # test in the file, which runs all of them each time anyway.
    #
    # Create one, pass it in Options or Budget, and close it when done.
    class Workers
      extend T::Sig

      Key = T.type_alias { [String, String, String, T::Array[String], T.nilable(T::Array[String])] }

      sig { returns(Integer) }
      attr_reader :started # processes started, for tests

      sig { void }
      def initialize
        @by_key = T.let({}, T::Hash[Key, Worker])
        @started = T.let(0, Integer)
      end

      # get returns the worker for tests in file under scope, starting it if
      # there is none or the last one died.
      sig { params(dir: String, file: String, scope: Scope, tests: T::Array[String], ruby: T.nilable(T::Array[String])).returns(Worker) }
      def get(dir, file, scope, tests, ruby)
        key = [dir, file, scope.serialize, scope == Scope::Alone ? tests.sort : [], ruby]
        w = @by_key[key]
        return w if w&.alive?

        w&.close
        args = JSON.generate("file" => file, "scope" => scope.serialize)
        w = Worker.new([*(ruby || Runner.ruby_command(dir)), T.must(DRIVERS[Runner.framework(file)]), args], dir)
        @started += 1
        @by_key[key] = w
      end

      # release ends the workers that run tests alone, as they serve nothing
      # else once those tests are done. Workers for the whole file stay, for
      # the file's other tests.
      sig { params(dir: String, file: String, tests: T::Array[String]).void }
      def release(dir, file, tests)
        @by_key.delete_if do |key, w|
          done = key[0] == dir && key[1] == file && key[2] == Scope::Alone.serialize && key[3] == tests.sort
          w.close if done
          done
        end
      end

      # close ends every worker.
      sig { void }
      def close
        @by_key.each_value(&:close)
        @by_key.clear
      end
    end
  end
end
