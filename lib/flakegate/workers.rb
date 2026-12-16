# typed: strict
# frozen_string_literal: true

require "fileutils"
require "json"
require "monitor"
require "socket"
require "tempfile"
require "tmpdir"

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

      # spawn starts a driver as a new process running cmd in dir, with env
      # added to the environment.
      sig { params(cmd: T::Array[String], dir: String, env: T::Hash[String, String]).returns(Worker) }
      def self.spawn(cmd, dir, env: {})
        files = Files.new
        reader, input = IO.pipe
        pid = T.unsafe(Process).spawn(env.merge("FLAKEGATE_EVENTS" => files.events), *cmd, chdir: dir,
                                      in: reader, out: File::NULL, err: files.stderr, pgroup: true)
        reader.close
        new(pid, input, files, forked: false)
      end

      # Files are where a worker's events, stderr and, when forked, exit status go.
      class Files
        extend T::Sig

        sig { returns(String) }
        attr_reader :dir

        sig { void }
        def initialize
          @dir = T.let(Dir.mktmpdir("flakegate-worker-"), String)
          File.write(events, "")
        end

        sig { returns(String) }
        def events = File.join(dir, "events.jsonl")

        sig { returns(String) }
        def stderr = File.join(dir, "stderr")

        sig { returns(String) }
        def status = File.join(dir, "status")
      end

      # forked is whether the preloader forked the process: then it is not
      # this process's child, and the preloader writes how it ended to files.status.
      sig { params(pid: Integer, input: IO, files: Files, forked: T::Boolean).void }
      def initialize(pid, input, files, forked:)
        @pid = pid
        @input = input
        @files = files
        @forked = forked
        @events = T.let(File.open(files.events), File)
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
        stderr = File.exist?(@files.stderr) ? File.read(@files.stderr).strip.lines.last(20).join : ""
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
        FileUtils.rm_rf(@files.dir)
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
        return reap_forked(wait) if @forked

        _, st = Process.wait2(@pid, wait ? 0 : Process::WNOHANG)
        return false unless st

        @status = st.signaled? ? "signal #{Signal.signame(T.must(st.termsig))}" : "exit status #{st.exitstatus}"
        true
      rescue Errno::ECHILD
        @status ||= "exited"
        true
      end

      # reap_forked reads how a forked process ended, which its preloader
      # writes once it has. Waiting, it gives up after a second: a preloader
      # that died writes nothing.
      sig { params(wait: T::Boolean).returns(T::Boolean) }
      def reap_forked(wait)
        (wait ? 50 : 1).times do |i|
          sleep 0.02 if i.positive?
          if File.exist?(@files.status)
            @status = File.read(@files.status)
            return true
          end
        end
        return false unless wait

        @status = "exited"
        true
      end

      # stop ends the process group, giving it a moment to exit cleanly.
      sig { void }
      def stop
        signal("TERM")
        20.times do
          return if reap

          sleep 0.05
        end
        signal("KILL")
        reap(wait: true)
      end

      # signal sends sig to the process's group, and to the process in case it
      # has not made its group yet.
      sig { params(sig: String).void }
      def signal(sig)
        [-@pid, @pid].each do |pid|
          Process.kill(sig, pid)
        rescue SystemCallError
          next
        end
      end
    end

    # Preloader is a process that has loaded a project's test helpers, and
    # usually its app, once, and forks a worker from that for each test
    # file: see driver/preload.rb. A forked worker starts in milliseconds,
    # where a new process would load everything again.
    class Preloader
      extend T::Sig

      # BOOT_TIMEOUT is how long loading may take, in seconds.
      BOOT_TIMEOUT = 600.0

      # failed says why the preloader could not start; nil if it did.
      sig { returns(T.nilable(String)) }
      attr_reader :failed

      sig { params(cmd: T::Array[String], dir: String, cancel: T.nilable(Cancel), env: T::Hash[String, String]).void }
      def initialize(cmd, dir, cancel, env: {})
        ours, theirs = UNIXSocket.pair
        @sock = T.let(ours, UNIXSocket)
        @err = T.let(Tempfile.new("flakegate-preload"), Tempfile)
        # macOS stops a forked process that uses some system libraries unless told not to, as Spring does.
        env = env.merge("OBJC_DISABLE_INITIALIZE_FORK_SAFETY" => "YES")
        @pid = T.let(T.unsafe(Process).spawn(env, *cmd, chdir: dir, in: File::NULL, out: File::NULL,
                                                        err: T.must(@err.path), 3 => theirs, pgroup: true), Integer)
        theirs.close
        @failed = T.let(nil, T.nilable(String))
        line = read_line(BOOT_TIMEOUT, cancel)
        if line != "ready"
          stderr = File.read(T.must(@err.path)).strip.lines.last(5).join
          @failed = [line&.delete_prefix("error ") || "exited while loading", stderr].reject(&:empty?).join("\n")
          close
        end
      end

      # fork returns a worker forked for file under scope ("alone", "file", or
      # "order" with a directory), or nil if the preloader is gone.
      sig { params(file: String, scope: String).returns(T.nilable(Worker)) }
      def fork(file, scope)
        return nil if @failed

        files = Worker::Files.new
        reader, input = IO.pipe
        begin
          @sock.send_io(reader)
          @sock.puts(JSON.generate("file" => file, "scope" => scope, "events" => files.events,
                                   "stderr" => files.stderr, "status" => files.status))
        rescue IOError, SystemCallError
          @failed = "the preloader exited"
        ensure
          reader.close
        end
        pid = @failed ? nil : read_line(30.0, nil)&.to_i
        unless pid&.positive?
          @failed ||= "the preloader did not fork"
          input.close
          FileUtils.rm_rf(files.dir)
          return nil
        end
        Worker.new(pid, input, files, forked: true)
      end

      # close ends the preloader. Workers it forked go on until they are closed.
      sig { void }
      def close
        return if @sock.closed?

        @sock.close
        exited = 25.times.any? do
          next true if Process.wait(@pid, Process::WNOHANG)

          sleep 0.02
          false
        rescue Errno::ECHILD # already reaped
          true
        end
        unless exited
          Process.kill("KILL", -@pid) rescue nil # rubocop:disable Style/RescueModifier
          Process.wait(@pid) rescue nil # rubocop:disable Style/RescueModifier
        end
        @err.close!
      end

      private

      # read_line reads a line from the preloader, or returns nil if it closed
      # the socket or timeout seconds passed. Cancel stops it and raises Cancelled.
      sig { params(timeout: Float, cancel: T.nilable(Cancel)).returns(T.nilable(String)) }
      def read_line(timeout, cancel)
        deadline = Runner.now + timeout
        while Runner.now < deadline
          if cancel&.reason
            close
            cancel.check!
          end
          next unless IO.select([@sock], nil, nil, 0.1)

          return @sock.gets&.chomp
        end
        nil
      end
    end

    # Workers keeps driver processes running between calls, so a rerun pays
    # nothing to start Ruby, Bundler and the app: only the first call for a test
    # does. A test rerun in many short rounds, under several conditions, would
    # otherwise pay that every round, and booting an app can take seconds.
    #
    # With preload, the first call for a test does not pay it either: workers
    # are forked from a Preloader that loaded the test helpers once per
    # project. Without fork, or if the helpers do not load in the preloader,
    # each worker is a new process.
    #
    # A worker that runs a test alone serves that test only, so no other test
    # leaves state in its process; one that runs a whole file serves every
    # test in the file, which runs all of them each time anyway.
    #
    # Create one, pass it in Options or Budget, and close it when done.
    class Workers
      extend T::Sig

      # dir, file, scope, tests (alone only), ruby, and which copy (see Condition#pair)
      Key = T.type_alias { [String, String, String, T::Array[String], T.nilable(T::Array[String]), Integer] }
      PreloadKey = T.type_alias { [String, Symbol, T.nilable(T::Array[String]), Integer] }

      # copy_env is the environment a copy of a worker gets beyond flakegate's
      # own (see Condition#pair). The second copy gets the next
      # TEST_ENV_NUMBER, as parallel_tests gives its second process, so an app
      # that names its test database, Redis namespace or tmp dir by it gets
      # its own in each copy, as in parallel CI; sharing one would show
      # collisions CI never has.
      sig { params(copy: Integer, env: T::Hash[String, T.nilable(String)]).returns(T::Hash[String, String]) }
      def self.copy_env(copy, env = ENV.to_h)
        return {} if copy.zero?

        { "TEST_ENV_NUMBER" => ([env["TEST_ENV_NUMBER"].to_i, 1].max + copy).to_s }
      end

      # unavailable says why copies cannot run in dir, as found by
      # Runner.call_pair, or nil.
      sig { params(dir: String).returns(T.nilable(String)) }
      def unavailable(dir) = @lock.synchronize { @unavailable[dir] }

      sig { params(dir: String, why: String).void }
      def mark_unavailable(dir, why) = @lock.synchronize { @unavailable[dir] ||= why }

      sig { returns(Integer) }
      attr_reader :started # processes started or forked, for tests

      # live is how many workers are running now.
      sig { returns(Integer) }
      def live = @lock.synchronize { @by_key.count { |_, w| w.alive? } }

      sig { returns(T::Array[String]) }
      attr_reader :preload_failures # why preloading did not work, once per project and framework

      sig { returns(Float) }
      attr_reader :boot_seconds # time spent starting preloaders, which load the app

      sig { params(preload: T::Boolean).void }
      def initialize(preload: true)
        @preload = T.let(preload && Process.respond_to?(:fork), T::Boolean)
        @by_key = T.let({}, T::Hash[Key, Worker])
        @preloaders = T.let({}, T::Hash[PreloadKey, Preloader])
        @started = T.let(0, Integer)
        @preload_failures = T.let([], T::Array[String])
        @boot_seconds = T.let(0.0, Float)
        @unavailable = T.let({}, T::Hash[String, String])
        # run_budget's lanes share one Workers: get, fresh, release and close
        # hold this, and a preloader's socket is used by one fork at a time.
        @lock = T.let(Monitor.new, Monitor)
      end

      # get returns the worker for tests in file under scope, starting it if
      # there is none or the last one died.
      sig do
        params(dir: String, file: String, scope: Scope, tests: T::Array[String], ruby: T.nilable(T::Array[String]),
               cancel: T.nilable(Cancel), copy: Integer).returns(Worker)
      end
      def get(dir, file, scope, tests, ruby, cancel: nil, copy: 0) = @lock.synchronize { get_locked(dir, file, scope, tests, ruby, cancel, copy) }

      # fresh starts a worker that runs fw's tests in group, a directory,
      # together, for one call: each call gets a new process, so no run leaves
      # state behind for the next. The caller closes it.
      sig do
        params(dir: String, group: String, fw: Symbol, ruby: T.nilable(T::Array[String]), cancel: T.nilable(Cancel)).returns(Worker)
      end
      def fresh(dir, group, fw, ruby, cancel: nil)
        @lock.synchronize do
          ruby_cmd = ruby || Runner.ruby_command(dir)
          @started += 1
          preloader(dir, fw, ruby_cmd, ruby, cancel, 0)&.fork(group, "order") ||
            Worker.spawn([*ruby_cmd, T.must(DRIVERS[fw]), JSON.generate("file" => group, "scope" => "order")], dir)
        end
      end

      # release ends the workers that run tests alone, as they serve nothing
      # else once those tests are done. Workers for the whole file stay, for
      # the file's other tests.
      sig { params(dir: String, file: String, tests: T::Array[String]).void }
      def release(dir, file, tests)
        done = @lock.synchronize do
          keys = @by_key.keys.select { |k| k[0] == dir && k[1] == file && k[2] == Scope::Alone.serialize && k[3] == tests.sort }
          keys.map { |k| @by_key.delete(k) }
        end
        done.each { |w| w&.close } # outside the lock: closing waits for the process to exit
      end

      # release_file ends the worker that runs file whole, once the file's
      # targets are done or until its turn comes: each holds a loaded app, and
      # a run over hundreds of files would otherwise keep hundreds of them.
      sig { params(dir: String, file: String).void }
      def release_file(dir, file)
        done = @lock.synchronize do
          keys = @by_key.keys.select { |k| k[0] == dir && k[1] == file && k[2] == Scope::WithFile.serialize }
          keys.map { |k| @by_key.delete(k) }
        end
        done.each { |w| w&.close }
      end

      # close ends every worker and preloader.
      sig { void }
      def close
        @lock.synchronize do
          @by_key.each_value(&:close)
          @by_key.clear
          @preloaders.each_value(&:close)
          @preloaders.clear
        end
      end

      private

      sig do
        params(dir: String, file: String, scope: Scope, tests: T::Array[String], ruby: T.nilable(T::Array[String]),
               cancel: T.nilable(Cancel), copy: Integer).returns(Worker)
      end
      def get_locked(dir, file, scope, tests, ruby, cancel, copy)
        key = [dir, file, scope.serialize, scope == Scope::Alone ? tests.sort : [], ruby, copy]
        w = @by_key[key]
        return w if w&.alive?

        w&.close
        ruby_cmd = ruby || Runner.ruby_command(dir)
        fw = Runner.framework(file)
        # A copy loads the app in its own preloader, with its own environment.
        w = preloader(dir, fw, ruby_cmd, ruby, cancel, copy)&.fork(file, scope.serialize)
        w ||= Worker.spawn([*ruby_cmd, T.must(DRIVERS[fw]), JSON.generate("file" => file, "scope" => scope.serialize)], dir,
                           env: Workers.copy_env(copy))
        @started += 1
        @by_key[key] = w
      end

      # preloader returns the preloader for fw's tests in dir for copy,
      # starting it on first use, or nil if preloading is off or did not work
      # there.
      sig do
        params(dir: String, fw: Symbol, cmd: T::Array[String], ruby: T.nilable(T::Array[String]),
               cancel: T.nilable(Cancel), copy: Integer).returns(T.nilable(Preloader))
      end
      def preloader(dir, fw, cmd, ruby, cancel, copy)
        return nil unless @preload

        key = [dir, fw, ruby, copy]
        p = @preloaders[key]
        unless p
          started = Runner.now
          p = @preloaders[key] = Preloader.new([*cmd, PRELOAD_DRIVER, JSON.generate("framework" => fw.to_s)], dir, cancel,
                                               env: Workers.copy_env(copy))
          @boot_seconds += Runner.now - started
        end
        if (why = p.failed)
          @preload_failures << "#{fw} in #{dir}: #{why}" unless @preload_failures.any? { |f| f.start_with?("#{fw} in #{dir}:") }
          return nil
        end
        p
      end
    end

    PRELOAD_DRIVER = T.let(File.expand_path("driver/preload.rb", __dir__), String)
  end
end
