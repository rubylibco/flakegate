# typed: strict
# frozen_string_literal: true

require "fileutils"
require "tmpdir"

module Flakegate
  # BaseCheck reruns failing tests on the base commit, to tell whether a
  # branch made a test flaky or it already was.
  #
  # A test that fails on a branch is not always the branch's fault: it may have
  # been flaky on the base branch for months. Blaming every pull request that
  # touches it teaches people to ignore the check. So each test that failed is
  # rerun on the merge base, in a separate git worktree, under the conditions it
  # failed under, and the two failure rates are compared.
  module BaseCheck
    # Error is a failure to check out the base commit.
    class Error < StandardError; end

    # LOCAL_FILES are paths a project usually keeps out of git but needs to
    # run its tests: Bundler's settings and installed gems, the database
    # config, Rails' keys and env files. A worktree has none of them, so each
    # that the branch's checkout has and the worktree lacks is linked into it.
    LOCAL_FILES = T.let([".bundle", "vendor/bundle", "config/database.yml", "config/master.key", "config/credentials",
                         ".env", ".env.test", ".env.test.local"].freeze, T::Array[String])

    # BASE_RUNS_FACTOR is how many times the branch's runs a test gets on base, at most.
    BASE_RUNS_FACTOR = 3

    # Worktree is a checkout of the base commit, next to the branch's.
    class Worktree
      extend T::Sig

      sig { returns(String) }
      attr_reader :commit # short hash of the merge base

      sig { returns(String) }
      attr_reader :dir # the project directory inside the worktree: where the tests run

      sig { returns(String) }
      attr_reader :root # the worktree's root

      # open checks out the merge base of base and HEAD into a temporary
      # worktree. dir is the project directory on the branch; the same
      # directory is used in the worktree. Close removes the worktree.
      sig { params(dir: String, base: String, cancel: T.nilable(Cancel)).returns(Worktree) }
      def self.open(dir, base, cancel: nil)
        dir = File.realpath(dir)
        repo = git(cancel, dir, "rev-parse", "--show-toplevel")
        rel = dir == repo ? "." : dir.delete_prefix("#{repo}/")
        commit = git(cancel, repo, "merge-base", base, "HEAD")
        short = git(cancel, repo, "rev-parse", "--short", commit)
        root = Dir.mktmpdir("flakegate-base-")
        begin
          git(cancel, repo, "worktree", "add", "--detach", "--quiet", root, commit)
        rescue Error, Cancelled
          FileUtils.rm_rf(root)
          raise
        end
        wt = new(short, rel == "." ? root : File.join(root, rel), root, repo)
        wt.link_local_files(dir)
        wt
      end

      sig { params(commit: String, dir: String, root: String, repo: String).void }
      def initialize(commit, dir, root, repo)
        @commit = commit
        @dir = dir
        @root = root
        @repo = repo
      end

      # link_local_files links each of LOCAL_FILES that the project at
      # branch_dir has and the worktree lacks, so the base commit runs with
      # the same gems, database and keys.
      sig { params(branch_dir: String).void }
      def link_local_files(branch_dir)
        LOCAL_FILES.each do |path|
          from = File.join(branch_dir, path)
          to = File.join(dir, path)
          next if !File.exist?(from) || File.exist?(to) || File.symlink?(to)

          FileUtils.mkdir_p(File.dirname(to))
          File.symlink(from, to)
        end
      end

      # close removes the worktree and git's record of it. It does not take the
      # run's cancel: a cancelled run must still clean up.
      sig { void }
      def close
        begin
          Worktree.git(nil, @repo, "worktree", "remove", "--force", @root)
        rescue Error
          nil # removed below anyway
        end
        FileUtils.rm_rf(@root)
        begin
          Worktree.git(nil, @repo, "worktree", "prune")
        rescue Error
          nil
        end
      end

      # check reruns the failing test r on base, spending at most share
      # seconds, and says whether the branch made it fail. It uses the
      # conditions r was run under, up to as many runs as r had, so the two
      # failure rates are comparable. The test is found on base by its name,
      # since its line may have moved.
      sig do
        params(r: Runner::Result, share: Float, ruby: T.nilable(T::Array[String]), workers: T.nilable(Runner::Workers),
               cancel: T.nilable(Cancel)).returns(Outcome)
      end
      def check(r, share, ruby: nil, workers: nil, cancel: nil)
        return Outcome.new(kind: Kind::NewTest, commit: commit) unless File.exist?(File.join(dir, r.file)) # the whole file is new

        test = r.name.empty? ? r.test : r.name
        begin
          missing = Runner.missing(dir, r.file, [test], ruby: ruby, cancel: cancel, workers: workers)
        rescue Runner::Error => e
          return Outcome.new(kind: Kind::Unchecked, commit: commit, err: e.message)
        end
        return Outcome.new(kind: Kind::NewTest, commit: commit) unless missing.empty?

        results, stopped = Runner.run_budget(
          [Runner::Target.new(dir: dir, file: r.file, test: test)],
          # Up to three times the branch's runs: a rare failure needs more runs on base to tell the two apart.
          Runner::Budget.new(total: share, max_runs: [BASE_RUNS_FACTOR * r.runs, 1].max, conditions: r.tallies.map(&:condition), ruby: ruby,
                             workers: workers),
          cancel: cancel
        )
        base = results.first || Runner::Result.new(file: r.file, test: test)
        kind, err = if stopped then [Kind::Unchecked, stopped]
                    elsif !base.err.empty? then [Kind::Unchecked, base.err]
                    elsif base.runs.zero? then [Kind::Unchecked, "it skipped itself every run"]
                    else [BaseCheck.judge(r, base), ""]
                    end
        Outcome.new(kind: kind, commit: commit, base: base, err: err)
      rescue Runner::Error => e
        Outcome.new(kind: Kind::Unchecked, commit: commit, err: e.message)
      end

      sig { params(cancel: T.nilable(Cancel), dir: String, args: String).returns(String) }
      def self.git(cancel, dir, *args)
        res = Shell.run(["git", *args], dir: dir, cancel: cancel)
        raise Error, "git #{args.join(" ")}: #{res.status}: #{res.stderr.strip}" unless res.success

        res.stdout.strip
      end
    end

    # Kind is what the base commit shows about a failing test.
    class Kind < T::Enum
      enums do
        NewTest = new # the test does not exist on base: the branch added it
        NotOnBase = new # it never failed on base in as many runs
        Worse = new # it fails on base too, but clearly less often
        Already = new # it fails on base about as often: the branch did not cause it
        # It never failed on base, but failed too rarely on the branch for that
        # to show a difference (1 failure in 300 runs against 0 in 900 is
        # chance as often as not): nothing shows the branch caused it.
        Inconclusive = new
        Unchecked = new # it could not be run on base, e.g. base does not load
      end
    end

    # Outcome is the result of rerunning one failing test on base.
    class Outcome < T::Struct
      extend T::Sig

      const :kind, Kind
      const :commit, String # short hash of the base commit
      const :base, T.nilable(Runner::Result) # the runs on base; nil for NewTest and some Unchecked
      const :err, String, default: "" # why it could not be checked, for Unchecked

      # blames reports whether the branch is to blame for the failures: every
      # outcome except Already and Inconclusive. A test that could not be
      # checked on base is blamed, since nothing shows the failures came from
      # before the branch.
      sig { returns(T::Boolean) }
      def blames = kind != Kind::Already && kind != Kind::Inconclusive

      # to_s says what base shows, e.g. "never failed on base abc1234 (0/200)".
      sig { returns(String) }
      def to_s
        runs = base ? "#{T.must(base).fails}/#{T.must(base).runs}" : "0/0"
        case kind
        when Kind::NewTest then "new test, not on base #{commit}"
        when Kind::NotOnBase then "never failed on base #{commit} (#{runs})"
        when Kind::Worse then "fails more than on base #{commit} (#{runs})"
        when Kind::Already then "fails as often on base #{commit} (#{runs}), so not caused by this change"
        when Kind::Inconclusive then "never failed on base #{commit} (#{runs}), but fails too rarely here to tell it from chance, so not blamed"
        else "could not check it on base #{commit}: #{err.lines.first.to_s.strip}"
        end
      end
    end

    class << self
      extend T::Sig

      # judge compares a test's runs on the branch with its runs on base. The
      # branch is blamed only when it fails clearly more (Diagnose.worse):
      # never failing on base says little when the branch failed once or
      # twice in hundreds of runs, and a gate that blames on chance teaches
      # people to ignore it.
      sig { params(branch: Runner::Result, base: Runner::Result).returns(Kind) }
      def judge(branch, base)
        a = Diagnose::Count.new(passes: branch.passes, fails: branch.fails)
        b = Diagnose::Count.new(passes: base.passes, fails: base.fails)
        worse = Diagnose.worse(a, b)
        if base.fails.zero? then worse ? Kind::NotOnBase : Kind::Inconclusive
        else worse ? Kind::Worse : Kind::Already
        end
      end
    end
  end
end
