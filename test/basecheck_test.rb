# typed: true
# frozen_string_literal: true

require "test_helper"
require "tmpdir"
require "open3"

class BaseCheckTest < Minitest::Test
  include Flakegate

  def res(passes, fails) = Runner::Result.new(file: "a_test.rb", test: "1", passes: passes, fails: fails)

  def test_judge
    [
      ["never failed on base", res(990, 10), res(1000, 0), BaseCheck::Kind::NotOnBase],
      ["once in 300 against none in 900 is chance", res(299, 1), res(900, 0), BaseCheck::Kind::Inconclusive],
      ["twice in 300 against none in 300 is chance", res(298, 2), res(300, 0), BaseCheck::Kind::Inconclusive],
      ["three in 300 against none in 900 is not", res(297, 3), res(900, 0), BaseCheck::Kind::NotOnBase],
      ["failing every run, never on base", res(0, 3), res(9, 0), BaseCheck::Kind::NotOnBase],
      ["same rate on base", res(990, 10), res(988, 12), BaseCheck::Kind::Already],
      ["fails every run on both", res(0, 3), res(0, 3), BaseCheck::Kind::Already],
      ["much worse than base", res(500, 500), res(990, 10), BaseCheck::Kind::Worse],
      ["a little worse is not clearly worse", res(985, 15), res(990, 10), BaseCheck::Kind::Already],
    ].each do |name, branch, base, want|
      assert_equal want, BaseCheck.judge(branch, base), name
    end
  end

  def test_outcome_blames
    { BaseCheck::Kind::NewTest => true, BaseCheck::Kind::NotOnBase => true, BaseCheck::Kind::Worse => true,
      BaseCheck::Kind::Already => false, BaseCheck::Kind::Inconclusive => false, BaseCheck::Kind::Unchecked => true }.each do |kind, want|
      assert_equal want, BaseCheck::Outcome.new(kind: kind, commit: "abc1234").blames, kind.serialize
    end
  end

  # A repo whose main has test_old failing and test_fixed passing, then a
  # branch that moves their lines, breaks test_fixed and adds test_new and a
  # new file. Each is looked up on base by name, as its line moved.
  def test_check_in_repo
    with_git_env do
      Dir.mktmpdir do |repo|
        repo = File.realpath(repo)
        git(repo, "init", "-q", "-b", "main")
        commit(repo, "main", {
                 "test/a_test.rb" => minitest_file('flunk "broken on main too"', ""),
                 "spec/a_spec.rb" => "RSpec.describe \"A\" do\n  it(\"old\") { raise \"broken on main too\" }\nend\n",
                 "local/.env.test" => "" # stands in for a file git ignores
               })
        git(repo, "checkout", "-q", "-b", "branch")
        commit(repo, "branch", {
                 "test/a_test.rb" => minitest_file('flunk "broken on main too"', 'flunk "broken by the branch"', pad: 3,
                                                                                                                 extra: "\n  def test_new\n    flunk \"new\"\n  end\n"),
                 "spec/a_spec.rb" => "\n\nRSpec.describe \"A\" do\n  it(\"old\") { raise \"broken on main too\" }\nend\n",
                 "test/b_test.rb" => "require \"minitest\"\n\nclass BTest < Minitest::Test\n  def test_b\n    flunk\n  end\nend\n"
               })
        File.write(File.join(repo, ".env.test"), "SECRET=1\n") # not in git: linked into the worktree

        wt = BaseCheck::Worktree.open(repo, "main")
        workers = Runner::Workers.new
        begin
          assert File.symlink?(File.join(wt.dir, ".env.test")), "the branch's .env.test is not linked into the worktree"
          failing = lambda do |file, name|
            Runner::Result.new(file: file, test: "99", name: name, fails: 3,
                               tallies: [Runner::Tally.new(condition: Runner::Condition.new, fails: 3)])
          end
          [
            [failing.call("test/a_test.rb", "ATest#test_old"), BaseCheck::Kind::Already],
            [failing.call("test/a_test.rb", "ATest#test_fixed"), BaseCheck::Kind::NotOnBase],
            [failing.call("test/a_test.rb", "ATest#test_new"), BaseCheck::Kind::NewTest],
            [failing.call("test/b_test.rb", "BTest#test_b"), BaseCheck::Kind::NewTest],
            [failing.call("spec/a_spec.rb", "A old"), BaseCheck::Kind::Already],
          ].each do |r, want|
            o = wt.check(r, 20.0, workers: workers)
            assert_equal want, o.kind, "#{r.name}: #{o}"
          end
          o = wt.check(failing.call("test/a_test.rb", "ATest#test_old"), 20.0, workers: workers)
          assert_includes o.to_s, "fails as often on base #{wt.commit} (9/9)" # up to BASE_RUNS_FACTOR times the branch's runs
        ensure
          workers.close
          wt.close
        end
        refute File.exist?(wt.root), "worktree #{wt.root} still there after close"
        assert_equal 1, git(repo, "worktree", "list").lines.size, "git still lists other worktrees"
      end
    end
  end

  # A test that already fails on the base branch is reported but does not fail
  # the run; one the branch breaks does. -base-check=false blames both.
  def test_run_compares_with_base
    with_git_env do
      Dir.mktmpdir do |repo|
        repo = File.realpath(repo)
        git(repo, "init", "-q", "-b", "main")
        commit(repo, "main", { "test/a_test.rb" => minitest_file('flunk "broken on main"', "") })
        git(repo, "checkout", "-q", "-b", "branch")
        args = %w[-base main -budget 6s -order=false -stress=false -leaks=false -tz=false]
        cli = lambda do |*extra|
          out = StringIO.new
          err = StringIO.new
          code = Dir.chdir(repo) { CLI.run([*args, *extra], out, err) }
          [code, out.string, err.string]
        end

        # The branch touches test_old, which already failed on main.
        commit(repo, "touch test_old", { "test/a_test.rb" => minitest_file('flunk "broken on main, still"', "") })
        md = File.join(repo, "..", "#{File.basename(repo)}-report.md")
        code, out, err = cli.call("-markdown", md)
        assert_equal 0, code, "only test_old affected: stdout #{out} stderr #{err}"
        assert_includes out, "fails as often on base"
        assert_includes File.read(md), "none made flaky by this change (1 more failed as often before this change)"
        File.delete(md)

        # Now the branch also breaks test_fixed, which passed on main.
        commit(repo, "break test_fixed", { "test/a_test.rb" => minitest_file('flunk "broken on main, still"', 'flunk "broken by the branch"') })
        code, out, err = cli.call
        assert_equal 1, code, "test_fixed broken: stdout #{out} stderr #{err}"
        assert_includes out, "never failed on base"

        # Without the check, the old failure fails the run too.
        git(repo, "reset", "-q", "--hard", "HEAD~1")
        code, out, = cli.call("-base-check=false")
        assert_equal 1, code, out
        refute_includes out, "on base"
      end
    end
  end

  private

  # The helpers below make throwaway git repos.
  GIT_ENV = {
    "GIT_CONFIG_GLOBAL" => File::NULL, "GIT_CONFIG_SYSTEM" => File::NULL,
    "GIT_AUTHOR_NAME" => "test", "GIT_AUTHOR_EMAIL" => "test@example.com",
    "GIT_COMMITTER_NAME" => "test", "GIT_COMMITTER_EMAIL" => "test@example.com"
  }.freeze

  # with_git_env runs the block with git set up to commit without the user's config.
  def with_git_env
    was = GIT_ENV.keys.to_h { |k| [k, ENV.fetch(k, nil)] }
    GIT_ENV.each { |k, v| ENV[k] = v }
    yield
  ensure
    was&.each { |k, v| ENV[k] = v }
  end

  def git(dir, *args)
    out, status = T.unsafe(Open3).capture2e("git", *args, chdir: dir)
    raise "git #{args.join(" ")}: #{out}" unless status.success?

    out.strip
  end

  def write(dir, files)
    files.each do |path, content|
      full = File.join(dir, path)
      FileUtils.mkdir_p(File.dirname(full))
      File.write(full, content)
    end
  end

  def commit(dir, msg, files)
    write(dir, files)
    git(dir, "add", ".")
    git(dir, "commit", "-q", "-m", msg)
  end

  # minitest_file is a test file with test_old and test_fixed, padded with
  # blank lines at the top so lines move between commits.
  def minitest_file(old, fixed, pad: 0, extra: "")
    "#{"\n" * pad}require \"minitest\"\n\nclass ATest < Minitest::Test\n  def test_old\n    #{old}\n  end\n\n  " \
      "def test_fixed\n    #{fixed}\n  end\n#{extra}end\n"
  end
end
