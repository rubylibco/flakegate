# typed: strict
# frozen_string_literal: true

require "prism"
require "pathname"
require "set"

module Flakegate
  # Changes finds the Ruby tests affected by a branch's changes.
  #
  # It does not read the diff as text. It parses the project with Prism and
  # builds a graph of which declarations use which: methods, constants,
  # classes and modules, and RSpec's groups, lets, hooks and shared examples,
  # in test and non-test files. A change to any declaration marks every test
  # that reaches it, directly or through other code.
  #
  # Ruby has no static types, so where Go's flakegate follows the type
  # checker, this resolves a call by what it can see: a call with no
  # receiver to the methods of the caller's class and the classes and
  # modules above it; Order.build to Order's; and a call on any other
  # receiver to every method of that name, unless the name is common (more
  # than AMBIGUOUS_OWNERS classes define it, as initialize, call and read
  # are), when only the classes the caller's file names count. A let is
  # seen only inside its group. It errs toward picking more tests, except
  # for code reached only by metaprogramming (send with a computed name,
  # define_method, method_missing) and common names called on a value whose
  # class the calling file never names.
  module Changes
    extend T::Sig

    # Error is a failure to find the changes, such as an unknown base ref.
    class Error < StandardError; end

    # Test is one test picked for rerunning.
    class Test < T::Struct
      const :file, String # test file relative to the directory given to find, e.g. "spec/orders_spec.rb"
      const :line, Integer # where the test starts
      const :name, String # e.g. "OrderTest#test_total" or "Order#total adds items"
      const :reason, String # "changed", or "uses changed <name>"
      const :risks, T::Array[String], default: [] # what in its code often makes tests flaky, e.g. "sleeps"; see RISKS
      const :depth, Integer, default: 0 # uses between it and the change: 0 if it changed, 1 if it uses the change directly

      extend T::Sig

      # weight is how much of the budget the test gets, relative to a test
      # with no risk: more for each risk, and for a test that changed itself,
      # since most flaky tests are flaky from the commit that adds them (Lam et
      # al., "Understanding Reproducibility and Characteristics of Flaky Tests
      # Through Test Reruns in Java Projects", ISSRE 2020).
      sig { returns(Float) }
      def weight = [1.0 + (0.5 * risks.size) + (reason == "changed" ? 0.5 : 0.0), MAX_WEIGHT].min
    end

    # ALL_LINES ends the range of an untracked file: every line is new.
    ALL_LINES = 2_147_483_647

    # LineRange is an inclusive range of line numbers in the new version of a file.
    LineRange = T.type_alias { T::Range[Integer] }

    # RISKS are what in a test's code often makes it flaky, after the causes in
    # Luo et al., "An Empirical Analysis of Flaky Tests" (FSE 2014), and the
    # features FlakeFlagger found predict flaky tests (Alshammari et al., ICSE
    # 2021). Each is matched in the test's own code and the hooks, lets and
    # helpers in its file it uses.
    RISKS = T.let({
      "sleeps" => /\bsleep\b/,
      "reads the clock" => /\b(Time\.(now|current)|Date\.(today|current)|DateTime\.now)\b/,
      "uses randomness" => /\b(rand|Random|SecureRandom|Faker)\b|\.(shuffle|sample)\b/,
      "starts threads" => /\b(Thread\.new|Concurrent::|Ractor\.new)/,
      "drives a browser" => /\b(visit|click_(on|button|link)|fill_in|have_(content|css|selector|text))\b|js: true/,
      "uses the network" => /\b(Net::HTTP|HTTParty|Faraday|RestClient|TCPSocket|URI\.open)\b/,
      "waits with a timeout" => /\b(Timeout\.timeout|wait_for|wait_until)\b/,
    }.freeze, T::Hash[String, Regexp])
    # FROZEN_CLOCK marks code that controls the clock, so reading it is no risk.
    FROZEN_CLOCK = T.let(/\b(travel_to|freeze_time|travel|Timecop)\b/, Regexp)
    # MAX_WEIGHT caps a test's share of the budget, as a multiple of a test with no risk.
    MAX_WEIGHT = 3.0

    # AMBIGUOUS_OWNERS is how many classes may define a method name before a
    # call to it on an unknown receiver counts only for the classes the
    # calling file names.
    AMBIGUOUS_OWNERS = 3

    # SKIP_DIRS are directories whose Ruby files are not the project's code or tests.
    SKIP_DIRS = T.let(%w[vendor node_modules tmp log coverage fixtures testdata].freeze, T::Array[String])

    class << self
      extend T::Sig

      # find returns the tests affected by changes since the merge base of base
      # and HEAD, including uncommitted edits and untracked .rb files. dir must be
      # inside a git repository; the Ruby files under dir are analyzed, and
      # Test#file is relative to dir. Changes to factories, fixtures, the
      # schema and app config reach tests too (see DataFiles).
      sig { params(dir: String, base: String, cancel: T.nilable(Cancel)).returns(T::Array[Test]) }
      def find(dir, base, cancel: nil)
        # Resolve symlinks so paths from git and from the file system agree (e.g. /var vs /private/var on macOS).
        dir = File.realpath(dir)
        root = File.realpath(git(cancel, dir, "rev-parse", "--show-toplevel"))
        merge_base = git(cancel, root, "merge-base", base, "HEAD")
        # Ruby, and the data files DataFiles reads.
        diff = git(cancel, root, "-c", "core.quotePath=false", "diff", "-U0",
                   "--no-color", "--no-ext-diff", "--find-renames", merge_base, "--", "*.rb", "*.yml", "*.yaml", "*.sql")
        untracked = git(cancel, root, "-c", "core.quotePath=false", "ls-files",
                        "--others", "--exclude-standard", "--", "*.rb", "*.yml", "*.yaml", "*.sql")

        all = T.let({}, T::Hash[String, T::Array[LineRange]]) # absolute path -> ranges
        parse_diff(diff).each { |file, ranges| all[File.join(root, file)] = ranges }
        untracked.split("\n").each { |f| all[File.join(root, f)] = [1..ALL_LINES] unless f.empty? }
        seeds = all.flat_map { |file, ranges| DataFiles.seeds(file, ranges) }
        changed = all.select { |file, _| file.end_with?(".rb") }
        return [] if changed.empty? && seeds.empty?

        listed = git(cancel, dir, "-c", "core.quotePath=false", "ls-files",
                     "--cached", "--others", "--exclude-standard", "--", "*.rb")
        files = listed.split("\n").map { |f| File.join(dir, f) }.select do |f|
          File.file?(f) && !Pathname(f).relative_path_from(dir).each_filename.any? { |seg| SKIP_DIRS.include?(seg) }
        end
        g = Graph.build(files)
        sources = T.let({}, T::Hash[String, T::Array[String]])

        hits = T.let({}.compare_by_identity, T::Hash[Node, [String, Integer]]) # test -> reason, depth
        add = lambda do |test, reason, depth|
          was = hits[test]
          hits[test] = [reason, depth] if was.nil? || depth < was[1]
        end
        g.affected_tests(changed).each do |test, cause, depth|
          add.call(test, cause.equal?(test) ? "changed" : "uses changed #{cause.name}", depth)
        end
        seeds.each { |s| reach_seed(g, s, root, sources).each { |test, reason, depth| add.call(test, reason, depth) } }

        hits.keys.sort_by(&:sort_key).filter_map do |test|
          rel = Pathname(test.file).relative_path_from(dir).to_s
          next if rel.start_with?("..")

          reason, depth = T.must(hits[test])
          Test.new(file: rel, line: test.first_line, name: test.name, reason: reason, risks: risks(test_code(test, sources)), depth: depth)
        end
      end

      # reach_seed returns the tests seed reaches, with the reason and depth
      # for each: through the test-side declarations its words match (the
      # factory or table is one use away from them), or every test under its
      # root, ranked last (DataFiles::APP_WIDE_DEPTH).
      sig do
        params(g: Graph, seed: Seed, root: String, sources: T::Hash[String, T::Array[String]])
          .returns(T::Array[[Node, String, Integer]])
      end
      def reach_seed(g, seed, root, sources)
        rel = Pathname(seed.file).relative_path_from(root).to_s
        under = "#{seed.root}/"
        nodes = g.by_file.select { |f, _| f.start_with?(under) }.values.flatten
        words = seed.words
        unless words
          return nodes.select { |n| n.kind == :test }.map { |t| [t, "loaded before every test: changed #{rel}", DataFiles::APP_WIDE_DEPTH] }
        end

        ranges = T.let({}, T::Hash[String, T::Array[LineRange]])
        nodes.each do |n|
          next unless %i[test let hook method part group].include?(n.kind)
          next unless Pathname(n.file).relative_path_from(seed.root).each_filename.first.then { |top| %w[spec test].include?(top) }

          lines = sources[n.file] ||= File.readlines(n.file)
          # A group's own line only: the code in it belongs to its examples, hooks and lets.
          last = n.kind == :group ? n.first_line : n.last_line
          next unless words.match?(T.must(lines[(n.first_line - 1)..(last - 1)]).join)

          (ranges[n.file] ||= []) << (n.first_line..last)
        end
        return [] if ranges.empty?

        g.affected_tests(ranges).map { |t, _, depth| [t, "uses #{seed.label} (#{rel})", depth + 1] }
      end

      # risks lists the RISKS found in code.
      sig { params(code: String).returns(T::Array[String]) }
      def risks(code)
        RISKS.filter_map do |name, re|
          next if name == "reads the clock" && FROZEN_CLOCK.match?(code)

          name if re.match?(code)
        end
      end

      # parse_diff returns the changed line ranges, in the new version, of each
      # file in a `git diff -U0` output. Paths are relative to the repo root.
      sig { params(diff: String).returns(T::Hash[String, T::Array[LineRange]]) }
      def parse_diff(diff)
        out = T.let({}, T::Hash[String, T::Array[LineRange]])
        file = T.let(nil, T.nilable(String))
        in_header = T.let(false, T::Boolean)
        diff.split("\n").each do |line|
          if line.start_with?("diff --git ")
            in_header = true
            file = nil
          elsif in_header && line.start_with?("+++ ")
            p = line.delete_prefix("+++ ")
            file = p == "/dev/null" ? nil : p.delete_prefix("b/") # nil: file deleted
          elsif line.start_with?("@@ ")
            in_header = false
            m = HUNK_RE.match(line)
            next if m.nil? || file.nil?

            start = m[1].to_i
            count = m[2] ? m[2].to_i : 1
            ranges = (out[file] ||= [])
            # Lines only deleted, just after line `start`: count that line as touched.
            ranges << (count.zero? ? start..start : start..(start + count - 1))
          end
        end
        out
      end

      private

      # test_code is the source of test and of the declarations in its file it
      # uses directly: its hooks, lets and helper methods.
      sig { params(test: Node, sources: T::Hash[String, T::Array[String]]).returns(String) }
      def test_code(test, sources)
        lines = sources[test.file] ||= File.readlines(test.file)
        [test, *test.uses.select { |n| n.file == test.file && %i[let hook method].include?(n.kind) }].map do |n|
          T.must(lines[(n.first_line - 1)..(n.last_line - 1)]).join
        end.join
      end

      sig { params(cancel: T.nilable(Cancel), dir: String, args: String).returns(String) }
      def git(cancel, dir, *args)
        res = Shell.run(["git", *args], dir: dir, cancel: cancel)
        raise Error, "git #{args.join(" ")}: #{res.status}: #{res.stderr.strip}" unless res.success

        res.stdout.strip
      end
    end

    HUNK_RE = T.let(/\A@@ -\d+(?:,\d+)? \+(\d+)(?:,(\d+))? @@/, Regexp)

    # Node is one declaration: a method, a constant, a class or module, or one
    # of RSpec's groups, lets, hooks, shared example groups and examples.
    class Node
      extend T::Sig

      sig { returns(Symbol) }
      # :method, :class, :const, :let, :hook, :group, :shared, :part (an example
      # in shared examples), :global (top-level code tests run after) or :test
      attr_reader :kind

      sig { returns(String) }
      attr_reader :name # display name, e.g. "Order#total"

      sig { returns(String) }
      attr_reader :ident # what code refers to it by, e.g. "total"

      sig { returns(String) }
      attr_reader :owner # last segment of the enclosing class or module, e.g. "Order"; "" at the top level

      sig { returns(String) }
      attr_reader :file

      sig { returns(Integer) }
      attr_reader :first_line, :last_line, :offset

      sig { returns(T::Set[Node]) }
      attr_reader :uses

      sig { params(kind: Symbol, name: String, ident: String, owner: String, file: String, loc: Prism::Location).void }
      def initialize(kind:, name:, ident:, owner:, file:, loc:)
        @kind = kind
        @name = name
        @ident = ident
        @owner = owner
        @file = file
        @first_line = T.let(loc.start_line, Integer)
        @last_line = T.let(loc.end_line, Integer)
        @offset = T.let(loc.start_offset, Integer)
        @uses = T.let(Set.new.compare_by_identity, T::Set[Node])
      end

      sig { returns(String) }
      def inspect = "#<Node #{kind} #{name} #{File.basename(file)}:#{first_line}>"

      sig { returns([String, String, Integer]) }
      def sort_key = [File.dirname(file), file, offset]
    end

    # Ref is a reference found in a declaration's code, before it is resolved.
    class Ref < T::Struct
      const :kind, Symbol # :call, :sym, :const or :shared
      const :name, String
      const :scope, String, default: "" # :call: the receiver constant; :const: the full path as written
      const :self_call, T::Boolean, default: false # :call with no receiver, or self
    end

    # Graph holds every declaration in the project and the declarations each one uses.
    class Graph
      extend T::Sig

      CALLABLE = T.let(%i[method let].freeze, T::Array[Symbol])

      sig { returns(T::Hash[String, T::Array[Node]]) }
      attr_reader :by_file

      # build parses files and links every declaration to the ones it uses.
      sig { params(files: T::Array[String]).returns(Graph) }
      def self.build(files)
        g = new
        files.each { |f| g.add_file(f) }
        g.link
        g
      end

      sig { void }
      def initialize
        @by_file = T.let({}, T::Hash[String, T::Array[Node]])
        @by_ident = T.let(Hash.new { |h, k| h[k] = [] }, T::Hash[String, T::Array[Node]])
        @refs = T.let({}.compare_by_identity, T::Hash[Node, T::Array[Ref]])
        # Implicit uses: an RSpec example uses its groups, a group its hooks, a
        # Minitest test its class's setup and teardown.
        @implicit = T.let({}.compare_by_identity, T::Hash[Node, T::Array[Node]])
        @superclass = T.let({}, T::Hash[String, String]) # class -> superclass, by last segment
        @mt_hooks = T.let(Hash.new { |h, k| h[k] = [] }, T::Hash[String, T::Array[Node]]) # class -> setup and teardown
        @mt_tests = T.let([], T::Array[[Node, String]]) # Minitest test and its class
        @globals = T.let([], T::Array[[Node, Symbol]]) # top-level code, and whose tests it reaches: :file, :rspec or :minitest
        @includes = T.let(Hash.new { |h, k| h[k] = [] }, T::Hash[String, T::Array[String]]) # class -> modules it includes, extends or prepends
        @nested = T.let(Hash.new { |h, k| h[k] = [] }, T::Hash[String, T::Array[String]]) # module -> modules defined in it (ClassMethods)
        @let_scope = T.let({}.compare_by_identity, T::Hash[Node, T.nilable(Node)]) # let -> its group; nil in shared examples, seen from anywhere
        @file_consts = T.let(Hash.new { |h, k| h[k] = Set.new }, T::Hash[String, T::Set[String]]) # file -> constants it names or defines
        @chains = T.let({}, T::Hash[String, T::Set[String]])
        @classes = T.let(Set.new, T::Set[String])
        @consts = T.let(Set.new, T::Set[String])
      end

      sig { params(file: String).void }
      def add_file(file)
        result = Prism.parse_file(file)
        FileWalker.new(self, file).walk(result.value)
      end

      # add records a declaration and the Prism node whose code it owns.
      sig { params(node: Node, idents: T::Array[String]).returns(Node) }
      def add(node, idents: [node.ident])
        (@by_file[node.file] ||= []) << node
        idents.uniq.each { |i| T.must(@by_ident[i]) << node }
        @refs[node] = []
        node
      end

      sig { params(node: Node, refs: T::Array[Ref]).void }
      def add_refs(node, refs) = T.must(@refs[node]).concat(refs)

      sig { params(user: Node, used: Node).void }
      def implicit(user, used) = (@implicit[user] ||= []) << used

      sig { params(klass: String, superclass: String).void }
      def superclass(klass, superclass) = @superclass[klass] = superclass

      sig { params(klass: String, mod: String).void }
      def include(klass, mod) = T.must(@includes[klass]) << mod

      sig { params(outer: String, inner: String).void }
      def nested(outer, inner) = T.must(@nested[outer]) << inner

      # let_scope records the group a let is seen in, or nil for one in shared examples.
      sig { params(let: Node, group: T.nilable(Node)).void }
      def let_scope(let, group) = @let_scope[let] = group

      sig { params(klass: String, hook: Node).void }
      def minitest_hook(klass, hook) = T.must(@mt_hooks[klass]) << hook

      sig { params(test: Node, klass: String).void }
      def minitest_test(test, klass) = @mt_tests << [test, klass]

      sig { params(node: Node, reach: Symbol).void }
      def global(node, reach) = @globals << [node, reach]

      # link turns every reference into edges to the declarations it may mean.
      sig { void }
      def link
        @refs.each do |node, refs|
          consts = T.must(@file_consts[node.file])
          consts << node.owner unless node.owner.empty?
          refs.each { |ref| consts << ref.name if ref.kind == :const }
        end
        @by_ident.each_value do |nodes|
          nodes.each do |n|
            @classes << n.ident if n.kind == :class
            @consts << n.ident if n.kind == :const
          end
        end
        @refs.each do |node, refs|
          refs.each { |ref| resolve(ref, node).each { |t| node.uses << t unless t.equal?(node) } }
        end
        @implicit.each { |user, used| used.each { |u| user.uses << u } }
        @mt_tests.each do |test, klass|
          seen = T.let(Set.new, T::Set[String])
          k = T.let(klass, T.nilable(String))
          while k && seen.add?(k)
            T.must(@mt_hooks[k]).each { |h| test.uses << h }
            k = @superclass[k]
          end
        end
        link_globals
      end

      # affected_tests walks back from the changed declarations to every test
      # that uses them, and returns those tests in file and line order with the
      # change each reaches and how many uses away it is (0 if it changed).
      sig { params(changed: T::Hash[String, T::Array[LineRange]]).returns(T::Array[[Node, Node, Integer]]) }
      def affected_tests(changed)
        users = T.let(Hash.new { |h, k| h[k] = [] }.compare_by_identity, T::Hash[Node, T::Array[Node]])
        @by_file.each_value do |nodes|
          nodes.each { |n| n.uses.each { |t| T.must(users[t]) << n } }
        end
        users.each_value { |list| list.sort_by!(&:sort_key) }

        cause = T.let({}.compare_by_identity, T::Hash[Node, Node])
        depth = T.let({}.compare_by_identity, T::Hash[Node, Integer])
        queue = T.let([], T::Array[Node])
        changed.each do |file, ranges|
          innermost(file, ranges).each do |n|
            cause[n] = n
            depth[n] = 0
            queue << n
          end
        end
        queue.sort_by!(&:sort_key)
        until queue.empty? # breadth first, so each test's depth is its shortest path
          n = T.must(queue.shift)
          users.fetch(n, []).each do |u|
            next if cause.key?(u)

            cause[u] = T.must(cause[n])
            # An example reaches its group's hooks and lets through the group: that step is not a use.
            depth[u] = T.must(depth[n]) + (n.kind == :group ? 0 : 1)
            queue << u
          end
        end

        cause.select { |n, _| n.kind == :test }.map { |n, c| [n, c, T.must(depth[n])] }.sort_by { |n, _, _| n.sort_key }
      end

      private

      # link_globals makes tests use the top-level code that runs before them:
      # their own file's, and for every test of a framework, its helpers'.
      sig { void }
      def link_globals
        return if @globals.empty?

        tests = @by_file.values.flatten.select { |n| n.kind == :test }
        @globals.each do |node, reach|
          tests.each do |t|
            hit = case reach
                  when :file then t.file == node.file
                  when :rspec then t.file.end_with?("_spec.rb")
                  else !t.file.end_with?("_spec.rb")
                  end
            t.uses << node if hit
          end
        end
      end

      # in_chain keeps the candidates defined in klass or above it: its
      # superclasses and the modules they include, extend or prepend, with
      # the modules nested in those (ActiveSupport::Concern's ClassMethods).
      sig { params(cands: T::Array[Node], klass: String).returns(T::Array[Node]) }
      def in_chain(cands, klass)
        chain = chain(klass)
        cands.select { |n| chain.include?(n.owner) }
      end

      sig { params(klass: String).returns(T::Set[String]) }
      def chain(klass)
        @chains[klass] ||= begin
          seen = T.let(Set.new, T::Set[String])
          todo = T.let([[klass, false]], T::Array[[String, T::Boolean]]) # name, and whether it is an included module
          until todo.empty?
            k, mod = T.must(todo.pop)
            next unless seen.add?(k)

            todo << [T.must(@superclass[k]), false] if @superclass.key?(k)
            @includes.fetch(k, []).each { |m| todo << [m, true] }
            @nested.fetch(k, []).each { |m| todo << [m, true] } if mod # an included module's ClassMethods, not a class's own nested classes
          end
          seen
        end
      end

      # seen keeps the candidates a call on an unknown receiver may mean, from
      # from's code: lets in its group (or in shared examples); and methods
      # of any class, unless the name is common, when only those of classes
      # from's file names or defines, or that from's class inherits.
      sig { params(cands: T::Array[Node], from: Node).returns(T::Array[Node]) }
      def seen(cands, from)
        lets, methods = cands.partition { |n| n.kind == :let }
        lets = lets.select { |l| let_seen?(l, from) }
        if methods.map(&:owner).uniq.size > AMBIGUOUS_OWNERS
          named = T.must(@file_consts[from.file])
          mine = from.owner.empty? ? Set.new : chain(from.owner)
          methods = methods.select { |m| m.owner.empty? || named.include?(m.owner) || mine.include?(m.owner) }
        end
        lets + methods
      end

      # let_seen? reports whether from's code can call let: from inside its
      # group, or from anywhere for a let in shared examples, or from shared
      # examples, which run inside whichever group includes them.
      sig { params(let: Node, from: Node).returns(T::Boolean) }
      def let_seen?(let, from)
        return true if %i[shared part].include?(from.kind)

        group = @let_scope.fetch(let, nil)
        return true if group.nil?

        from.file == group.file && from.first_line >= group.first_line && from.last_line <= group.last_line
      end

      # innermost returns, for each changed line in file, the smallest
      # declaration around it, so a change inside a method marks the method,
      # not its class.
      sig { params(file: String, ranges: T::Array[LineRange]).returns(T::Array[Node]) }
      def innermost(file, ranges)
        nodes = @by_file.fetch(file, [])
        return [] if nodes.empty?

        last = nodes.map(&:last_line).max.to_i
        at = T.let([], T::Array[T.nilable(Node)])
        nodes.sort_by { |n| -(n.last_line - n.first_line) }.each do |n|
          (n.first_line..n.last_line).each { |l| at[l] = n }
        end
        found = T.let(Set.new.compare_by_identity, T::Set[Node])
        ranges.each do |r|
          lo = [r.begin, 1].max
          hi = [r.end, last].min
          (lo..hi).each { |l| (n = at[l]) && found << n }
        end
        found.to_a.sort_by(&:sort_key)
      end

      # resolve returns the declarations ref, found in from's code, may mean.
      sig { params(ref: Ref, from: Node).returns(T::Array[Node]) }
      def resolve(ref, from)
        cands = @by_ident.fetch(ref.name, [])
        case ref.kind
        when :call, :sym
          cands = cands.select { |n| CALLABLE.include?(n.kind) }
          return [] if cands.empty?

          if ref.kind == :call && !ref.scope.empty? # Order.build: Order's, or what it inherits and includes
            known = @classes.include?(ref.scope)
            if known
              found = in_chain(cands, ref.scope)
              return found unless found.empty?
            end
            # Object's initialize, or a method of a library's class.
            return [] if ref.name == "initialize" || !(known || @consts.include?(ref.scope))
          elsif (ref.kind == :sym || ref.self_call) && !from.owner.empty? # self's, as are names in its class body (before_action :x)
            found = in_chain(cands.reject { |n| n.kind == :let }, from.owner)
            return found unless found.empty?
          end
          return [] if ref.name == "initialize" # called only through new and super

          seen(cands, from)
        when :const
          cands = cands.select { |n| n.kind == :class || n.kind == :const }
          exact = cands.select { |n| n.name == ref.scope || n.name.end_with?("::#{ref.scope}") }
          exact.empty? ? cands : exact
        when :shared
          cands.select { |n| n.kind == :shared }
        else
          []
        end
      end
    end

    # FileWalker finds the declarations in one file and the references in each.
    class FileWalker
      extend T::Sig

      GROUPS = T.let(%i[describe context feature example_group xdescribe xcontext xfeature fdescribe fcontext ffeature].freeze, T::Array[Symbol])
      SHARED = T.let(%i[shared_examples shared_examples_for shared_context].freeze, T::Array[Symbol])
      EXAMPLES = T.let(%i[it specify example scenario its focus fit fspecify fexample fscenario xit xspecify xexample xscenario].freeze, T::Array[Symbol])
      LETS = T.let(%i[let let! subject subject! given given!].freeze, T::Array[Symbol])
      HOOKS = T.let(%i[before after around prepend_before append_before prepend_after append_after].freeze, T::Array[Symbol])
      INCLUDE_SHARED = T.let(%i[it_behaves_like it_should_behave_like include_examples include_context].freeze, T::Array[Symbol])
      MINITEST_HOOKS = T.let(%w[setup teardown before_setup after_setup before_teardown after_teardown].freeze, T::Array[String])

      # MACROS are class-body calls that define methods without a def, and the
      # names each defines for an argument n (singular is n without a final s).
      MACROS = T.let({
        attr_reader: ->(n) { [n] }, attr: ->(n) { [n] },
        attr_writer: ->(n) { ["#{n}="] },
        attr_accessor: ->(n) { [n, "#{n}="] },
        attribute: ->(n) { [n, "#{n}="] },
        class_attribute: ->(n) { [n, "#{n}=", "#{n}?"] },
        cattr_reader: ->(n) { [n] }, mattr_reader: ->(n) { [n] },
        cattr_accessor: ->(n) { [n, "#{n}="] }, mattr_accessor: ->(n) { [n, "#{n}="] },
        alias_method: ->(n) { [n] },
        define_method: ->(n) { [n] }, define_singleton_method: ->(n) { [n] },
        delegate: ->(n) { [n] },
        scope: ->(n) { [n] },
        has_many: ->(n) { [n, "#{n}=", "#{n.delete_suffix("s")}_ids", "#{n.delete_suffix("s")}_ids="] },
        has_and_belongs_to_many: ->(n) { [n, "#{n}=", "#{n.delete_suffix("s")}_ids", "#{n.delete_suffix("s")}_ids="] },
        has_one: ->(n) { [n, "#{n}=", "build_#{n}", "create_#{n}", "create_#{n}!"] },
        belongs_to: ->(n) { [n, "#{n}=", "build_#{n}", "create_#{n}", "create_#{n}!"] },
      }.freeze, T::Hash[Symbol, T.proc.params(n: String).returns(T::Array[String])])
      # Macros that name one method; the others name one per argument.
      ONE_NAME = T.let(%i[alias_method define_method define_singleton_method scope].freeze, T::Array[Symbol])

      # Context is where the walk is: the enclosing namespace, RSpec groups and class.
      class Context < T::Struct
        const :ns, T::Array[String], default: []
        const :groups, T::Array[Node], default: [] # enclosing RSpec groups, outermost first
        const :descs, T::Array[String], default: [] # their descriptions
        const :shared, T::Boolean, default: false # inside shared examples
        const :singleton, T::Boolean, default: false # inside class << self
      end

      sig { params(graph: Graph, file: String).void }
      def initialize(graph, file)
        @graph = graph
        @file = file
        @spec = T.let(file.end_with?("_spec.rb") || file.include?("/spec/"), T::Boolean)
        base = File.basename(file)
        @minitest = T.let(base.end_with?("_test.rb") || base.start_with?("test_"), T::Boolean)
        @own = T.let(Set.new.compare_by_identity, T::Set[Prism::Node]) # Prism nodes that are declarations
        @scans = T.let([], T::Array[[Node, Prism::Node]])
        @described = T.let({}.compare_by_identity, T::Hash[Node, String]) # declaration -> the class its outermost describe names
      end

      sig { params(program: Prism::Node).void }
      def walk(program)
        if program.is_a?(Prism::ProgramNode)
          program.statements.body.each do |stmt|
            reach = global_reach(stmt)
            if reach
              g = declare(:global, stmt, name: "top-level code at #{File.basename(@file)}:#{stmt.location.start_line}", ident: "", ctx: Context.new)
              @graph.global(g, reach)
            end
            visit(stmt, Context.new)
          end
        else
          visit(program, Context.new)
        end
        @scans.each { |node, root| @graph.add_refs(node, scan(root, @described.fetch(node, ""))) }
      end

      private

      # global_reach says whose tests a top-level statement runs before, or nil
      # if none: RSpec.configure and helper files (spec_helper.rb,
      # rails_helper.rb, test_helper.rb, spec/support, test/support) reach every
      # test of their framework, and a test file's own top-level code, such as
      # its requires, reaches the tests in it. Declarations are not top-level code.
      sig { params(stmt: Prism::Node).returns(T.nilable(Symbol)) }
      def global_reach(stmt)
        case stmt
        when Prism::ClassNode, Prism::ModuleNode, Prism::DefNode, Prism::ConstantWriteNode,
             Prism::ConstantOrWriteNode, Prism::ConstantPathWriteNode
          return nil
        when Prism::CallNode
          recv = stmt.receiver
          rspec = recv.nil? || (recv.is_a?(Prism::ConstantReadNode) && recv.name == :RSpec)
          return :rspec if recv.is_a?(Prism::ConstantReadNode) && recv.name == :RSpec && stmt.name == :configure
          return nil if rspec && stmt.block && (GROUPS + SHARED).include?(stmt.name) # a group: a declaration
        end

        base = File.basename(@file)
        if %w[spec_helper.rb rails_helper.rb].include?(base) || @file.include?("/spec/support/") then :rspec
        elsif base == "test_helper.rb" || @file.include?("/test/support/") then :minitest
        elsif @file.end_with?("_spec.rb") || @minitest then :file
        end
      end

      sig { params(node: T.nilable(Prism::Node), ctx: Context).void }
      def visit(node, ctx)
        return if node.nil?

        case node
        when Prism::ClassNode, Prism::ModuleNode
          visit_namespace(node, ctx)
        when Prism::SingletonClassNode
          visit(node.body, Context.new(ns: ctx.ns, groups: ctx.groups, descs: ctx.descs, shared: ctx.shared, singleton: true))
        when Prism::DefNode
          visit_def(node, ctx)
        when Prism::ConstantWriteNode, Prism::ConstantOrWriteNode
          declare(:const, node, name: qualify(ctx, node.name.to_s), ident: node.name.to_s, ctx: ctx)
        when Prism::ConstantPathWriteNode
          name = node.target.name.to_s
          declare(:const, node, name: qualify(ctx, node.target.slice), ident: name, ctx: ctx)
        when Prism::AliasMethodNode
          new_name = node.new_name
          if new_name.is_a?(Prism::SymbolNode) && !ctx.ns.empty?
            name = new_name.unescaped.to_s
            declare(:method, node, name: "#{ctx.ns.join("::")}##{name} (alias)", ident: name, ctx: ctx)
          end
        when Prism::CallNode
          visit_call(node, ctx)
        else
          node.compact_child_nodes.each { |c| visit(c, ctx) }
        end
      end

      sig { params(node: T.any(Prism::ClassNode, Prism::ModuleNode), ctx: Context).void }
      def visit_namespace(node, ctx)
        path = node.constant_path.slice
        full = qualify(ctx, path)
        ident = path.split("::").last.to_s
        declare(:class, node, name: full, ident: ident, ctx: ctx)
        if node.is_a?(Prism::ClassNode) && node.superclass
          @graph.superclass(ident, T.must(node.superclass).slice.split("::").last.to_s)
        end
        @graph.nested(ctx.ns.last.to_s, ident) unless ctx.ns.empty?
        inner = Context.new(ns: [*ctx.ns, *path.split("::")], groups: ctx.groups, descs: ctx.descs, shared: ctx.shared)
        visit(node.body, inner)
      end

      sig { params(node: Prism::DefNode, ctx: Context).void }
      def visit_def(node, ctx)
        name = node.name.to_s
        klass = ctx.ns.join("::")
        singleton = ctx.singleton || node.receiver.is_a?(Prism::SelfNode)
        display = klass.empty? ? name : "#{klass}#{singleton ? "." : "#"}#{name}"
        if @minitest && !klass.empty? && name.start_with?("test_") && ctx.groups.empty?
          test = declare(:test, node, name: "#{klass}##{name}", ident: name, ctx: ctx)
          @graph.minitest_test(test, ctx.ns.last.to_s)
          return
        end
        n = declare(:method, node, name: display, ident: name, ctx: ctx)
        @graph.minitest_hook(ctx.ns.last.to_s, n) if MINITEST_HOOKS.include?(name) && !klass.empty?
      end

      sig { params(node: Prism::CallNode, ctx: Context).void }
      def visit_call(node, ctx)
        name = node.name
        block = node.block
        rspec_receiver = node.receiver.nil? || (node.receiver.is_a?(Prism::ConstantReadNode) && node.receiver&.slice == "RSpec")
        rspec = rspec_receiver && (@spec || !ctx.groups.empty? || !node.receiver.nil?)
        return if visit_macro(node, ctx)

        if %i[include extend prepend].include?(name) && node.receiver.nil? && !ctx.ns.empty?
          node.arguments&.arguments&.each do |a|
            @graph.include(ctx.ns.last.to_s, a.slice.split("::").last.to_s) if a.is_a?(Prism::ConstantReadNode) || a.is_a?(Prism::ConstantPathNode)
          end
        end

        unless block.is_a?(Prism::BlockNode)
          node.compact_child_nodes.each { |c| visit(c, ctx) }
          return
        end

        desc = description(node)
        if rspec && GROUPS.include?(name)
          group = declare(:group, node, name: "describe #{join_desc([*ctx.descs, desc])}", ident: "", ctx: ctx, scan: false)
          @scans << [group, node] # its arguments and the calls in its body, such as it_behaves_like
          visit(block.body, Context.new(ns: ctx.ns, groups: [*ctx.groups, group], descs: [*ctx.descs, desc], shared: ctx.shared))
        elsif rspec && SHARED.include?(name)
          shared = declare(:shared, node, name: "#{name} #{desc}", ident: string_arg(node), ctx: ctx, scan: false)
          @scans << [shared, node]
          visit(block.body, Context.new(ns: ctx.ns, groups: [*ctx.groups, shared], descs: [*ctx.descs, desc], shared: true))
        elsif rspec && EXAMPLES.include?(name) && !ctx.groups.empty?
          full = join_desc([*ctx.descs, desc])
          if ctx.shared
            part = declare(:part, node, name: "example #{full.inspect}", ident: "", ctx: ctx)
            @graph.implicit(T.must(ctx.groups.last), part)
          else
            test = declare(:test, node, name: full, ident: "", ctx: ctx)
            ctx.groups.each { |g| @graph.implicit(test, g) }
          end
          visit(block.body, ctx)
        elsif rspec && LETS.include?(name) && !ctx.groups.empty?
          sym = node.arguments&.arguments&.first
          let_name = sym.is_a?(Prism::SymbolNode) ? sym.unescaped : "subject"
          idents = name.to_s.start_with?("subject") ? [let_name, "subject"] : [let_name]
          let = declare(:let, node, name: "#{name}(:#{let_name}) in #{join_desc(ctx.descs)}", ident: let_name, ctx: ctx, idents: idents)
          @graph.let_scope(let, ctx.shared ? nil : ctx.groups.last)
          visit(block.body, ctx)
        elsif rspec && HOOKS.include?(name) && !ctx.groups.empty?
          hook = declare(:hook, node, name: "#{name} hook in #{join_desc(ctx.descs)}", ident: "", ctx: ctx)
          @graph.implicit(T.must(ctx.groups.last), hook)
          visit(block.body, ctx)
        elsif @minitest && node.receiver.nil? && name == :test && ctx.groups.empty? && !ctx.ns.empty?
          # ActiveSupport::TestCase's test "does a thing" do ... end defines test_does_a_thing.
          klass = ctx.ns.join("::")
          test = declare(:test, node, name: "#{klass}#test_#{string_arg(node).gsub(/\s+/, "_")}", ident: "", ctx: ctx)
          @graph.minitest_test(test, ctx.ns.last.to_s)
          visit(block.body, ctx)
        elsif node.receiver.nil? && %i[setup teardown].include?(name) && !ctx.ns.empty? && ctx.groups.empty?
          hook = declare(:hook, node, name: "#{name} in #{ctx.ns.join("::")}", ident: "", ctx: ctx)
          @graph.minitest_hook(ctx.ns.last.to_s, hook)
          visit(block.body, ctx)
        else
          node.compact_child_nodes.each { |c| visit(c, ctx) }
        end
      end

      # visit_macro declares the methods a macro such as attr_reader, scope or
      # has_many defines, and reports whether node was one. In a Minitest file a
      # define_method whose name starts with test_ defines a test, perhaps one of
      # several made in a loop; the runner takes them all by its line.
      sig { params(node: Prism::CallNode, ctx: Context).returns(T::Boolean) }
      def visit_macro(node, ctx)
        make = MACROS[node.name]
        return false if make.nil? || !(node.receiver.nil? || node.receiver.is_a?(Prism::SelfNode)) || ctx.ns.empty?

        klass = ctx.ns.join("::")
        args = node.arguments&.arguments || []
        first = args.first
        if @minitest && node.name == :define_method && ctx.groups.empty? && first &&
           first.slice.delete_prefix(":").delete_prefix('"').start_with?("test_")
          label = case first
                  when Prism::SymbolNode, Prism::StringNode then first.unescaped.to_s
                  else first.slice.delete_prefix(":").delete_prefix('"').delete_suffix('"')
                  end
          test = declare(:test, node, name: "#{klass}##{label}", ident: "", ctx: ctx)
          @graph.minitest_test(test, ctx.ns.last.to_s)
        else
          literals = args.filter_map do |a|
            case a
            when Prism::SymbolNode, Prism::StringNode then a.unescaped.to_s
            end
          end
          literals = literals.first(1) if ONE_NAME.include?(node.name)
          literals = literals.map { |n| delegate_name(node, n) } if node.name == :delegate
          return false if literals.empty?

          sep = node.name == :scope || node.name == :define_singleton_method || ctx.singleton ? "." : "#"
          declare(:method, node, name: "#{klass}#{sep}#{literals.join(", ")} (#{node.name})", ident: T.must(literals.first),
                                 ctx: ctx, idents: literals.flat_map { |n| make.call(n) })
        end
        node.compact_child_nodes.each { |c| visit(c, ctx) }
        true
      end

      # delegate_name is the method `delegate name, to: x, prefix: p` defines.
      sig { params(node: Prism::CallNode, name: String).returns(String) }
      def delegate_name(node, name)
        opts = node.arguments&.arguments&.find { |a| a.is_a?(Prism::KeywordHashNode) }
        return name unless opts.is_a?(Prism::KeywordHashNode)

        prefix = option(opts, "prefix")
        case prefix
        when Prism::TrueNode
          to = option(opts, "to")
          to.is_a?(Prism::SymbolNode) ? "#{to.unescaped}_#{name}" : name
        when Prism::SymbolNode, Prism::StringNode then "#{prefix.unescaped}_#{name}"
        else name
        end
      end

      # option is the value of key: in a call's keyword arguments, or nil.
      sig { params(opts: Prism::KeywordHashNode, key: String).returns(T.nilable(Prism::Node)) }
      def option(opts, key)
        opts.elements.each do |e|
          next unless e.is_a?(Prism::AssocNode)

          k = e.key
          return e.value if k.is_a?(Prism::SymbolNode) && k.unescaped == key
        end
        nil
      end

      sig do
        params(kind: Symbol, node: Prism::Node, name: String, ident: String, ctx: Context,
               scan: T::Boolean, idents: T.nilable(T::Array[String])).returns(Node)
      end
      def declare(kind, node, name:, ident:, ctx:, scan: true, idents: nil)
        n = Node.new(kind: kind, name: name, ident: ident, owner: ctx.ns.last.to_s, file: @file, loc: node.location)
        @graph.add(n, idents: (idents || [ident]).reject(&:empty?))
        described = ctx.descs.first.to_s
        @described[n] = described.split("::").last.to_s if described.match?(/\A(::)?[A-Z]\w*(::[A-Z]\w*)*\z/)
        @own << node
        @scans << [n, node] if scan
        n
      end

      # scan collects the references in a declaration's own code, leaving out
      # the declarations nested in it, which have their own. described is the
      # class described_class means there, or "".
      sig { params(root: Prism::Node, described: String).returns(T::Array[Ref]) }
      def scan(root, described = "")
        refs = T.let([], T::Array[Ref])
        stack = T.let([root], T::Array[Prism::Node])
        until stack.empty?
          node = T.must(stack.pop)
          next if !node.equal?(root) && @own.include?(node)

          case node
          when Prism::CallNode
            recv = node.receiver
            scope = if recv.is_a?(Prism::ConstantReadNode) || recv.is_a?(Prism::ConstantPathNode) then recv.slice.split("::").last.to_s
                    elsif recv.is_a?(Prism::CallNode) && recv.name == :described_class && recv.receiver.nil? then described
                    else ""
                    end
            refs << Ref.new(kind: :call, name: node.name.to_s, scope: scope, self_call: recv.nil? || recv.is_a?(Prism::SelfNode))
            refs << Ref.new(kind: :call, name: "initialize", scope: scope) if node.name == :new && !scope.empty?
            refs << Ref.new(kind: :shared, name: string_arg(node)) if INCLUDE_SHARED.include?(node.name)
          when Prism::SymbolNode
            refs << Ref.new(kind: :sym, name: node.unescaped)
          when Prism::ConstantReadNode
            refs << Ref.new(kind: :const, name: node.name.to_s, scope: node.name.to_s)
          when Prism::ConstantPathNode
            refs << Ref.new(kind: :const, name: node.name.to_s, scope: node.slice.delete_prefix("::"))
            next # Order::Item refers to Item, not to Order's own code
          end
          stack.concat(node.compact_child_nodes)
        end
        refs
      end

      sig { params(ctx: Context, name: String).returns(String) }
      def qualify(ctx, name) = name.start_with?("::") ? name.delete_prefix("::") : [*ctx.ns, name].join("::")

      # description is what an RSpec call describes: its string, constant or symbol.
      sig { params(node: Prism::CallNode).returns(String) }
      def description(node)
        arg = node.arguments&.arguments&.first
        case arg
        when Prism::StringNode then arg.unescaped
        when Prism::SymbolNode then ":#{arg.unescaped}"
        when Prism::InterpolatedStringNode then arg.slice.delete_prefix('"').delete_suffix('"')
        when nil then ""
        else arg.slice
        end
      end

      sig { params(node: Prism::CallNode).returns(String) }
      def string_arg(node)
        arg = node.arguments&.arguments&.first
        case arg
        when Prism::StringNode, Prism::SymbolNode then arg.unescaped
        else ""
        end
      end

      # join_desc joins descriptions as RSpec's full_description does: with
      # spaces, except before "#", "." and "::".
      sig { params(descs: T::Array[String]).returns(String) }
      def join_desc(descs)
        descs.reject(&:empty?).each_with_index.map do |d, i|
          i.positive? && !d.start_with?("#", ".", "::") ? " #{d}" : d
        end.join
      end
    end
  end
end
