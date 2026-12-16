# typed: strict
# frozen_string_literal: true

module Flakegate
  module Changes
    # Seed is a changed file that tests reach without calling into it as code:
    # a factory, a fixture, the schema, or app config. A seed with words reaches
    # the tests whose code (or the lets, hooks and helpers they use) matches
    # them; one without reaches every test under root.
    class Seed < T::Struct
      const :file, String # the changed file, absolute
      const :label, String # what changed, for the reason, e.g. "factory :user"
      const :root, String # the app the file belongs to: only its tests are reached
      const :words, T.nilable(Regexp) # how test code uses it; nil: every test under root
    end

    # DataFiles turns changes to files that are not code the graph follows into
    # seeds. Without it a pull request that only changes a factory, a fixture,
    # db/schema.rb or an initializer picks no tests and passes unchecked.
    #
    # Ruby-only (Go's flakegate has no equivalent).
    module DataFiles
      extend T::Sig

      # APP_WIDE_DEPTH is the depth given to tests reached only because a
      # change reaches every test, such as an initializer's: they are ranked
      # after every test the change reaches by a use, and -max-tests cuts
      # them first.
      APP_WIDE_DEPTH = 100

      # FACTORY_CALLS are the FactoryBot methods that name a factory by its first argument.
      FACTORY_CALLS = T.let(%w[
        create build build_stubbed attributes_for create_list build_list build_stubbed_list attributes_for_list
        create_pair build_pair build_stubbed_pair association
      ].freeze, T::Array[String])

      class << self
        extend T::Sig

        # seeds returns what a change to ranges of file reaches, or nothing if
        # file is code the graph follows (or a file no test depends on).
        sig { params(file: String, ranges: T::Array[LineRange]).returns(T::Array[Seed]) }
        def seeds(file, ranges)
          if (m = %r{\A(.*?)/(?:test|spec)/factories(?:/.*)?\.rb\z}.match(file))
            factory_seeds(file, ranges, T.must(m[1]))
          elsif file.end_with?("/factories.rb") && (m = %r{\A(.*?)/(?:test|spec)/}.match(file))
            factory_seeds(file, ranges, T.must(m[1]))
          elsif (m = %r{\A(.*?)/(?:test|spec)/fixtures/(.+)\.ya?ml\z}.match(file))
            [table_seed(file, T.must(m[2]).tr("/", "_"), T.must(m[1]))]
          elsif (m = %r{\A(.*)/db/schema\.rb\z}.match(file))
            schema_seeds(file, ranges, T.must(m[1]))
          elsif (m = %r{\A(.*)/db/(?:structure\.sql|seeds\.rb)\z}.match(file))
            [app_wide(file, T.must(m[1]))]
          elsif (m = %r{\A(.*)/config/(.+)\z}.match(file))
            rest = T.must(m[2])
            # Translations change text, not how tests behave; credentials are encrypted.
            return [] if rest.start_with?("locales/") || !rest.match?(/\.(?:rb|ya?ml)\z/)

            [app_wide(file, T.must(m[1]))]
          else
            []
          end
        end

        # model is the class name Rails gives a table, e.g. "categories" -> "Category".
        sig { params(table: String).returns(String) }
        def model(table)
          parts = table.split("_")
          last = parts.pop.to_s
          single = if last.end_with?("ies") then "#{last[0...-3]}y"
                   elsif last.match?(/(?:ss|sh|ch|x|z|status|alias|bus)es\z/) then last[0...-2].to_s
                   elsif last.end_with?("s") && !last.end_with?("ss") then last[0...-1].to_s
                   else last
                   end
          [*parts, single].map(&:capitalize).join
        end

        private

        sig { params(file: String, root: String).returns(Seed) }
        def app_wide(file, root) = Seed.new(file: file, label: "", root: root)

        # table_seed reaches the tests that load a table's fixtures by name
        # (users(:one), fixtures :users) or name its model.
        sig { params(file: String, table: String, root: String).returns(Seed) }
        def table_seed(file, table, root)
          t = Regexp.escape(table)
          words = /\b#{t}\(|\bfixtures\b[^\n]*:#{t}\b|\b#{Regexp.escape(model(table))}\b/
          Seed.new(file: file, label: "table #{table}", root: root, words: words)
        end

        # factory_seeds reaches the tests that use the factories a change is
        # in, with the factories nested in them, which inherit what changed. A
        # change outside any factory (a sequence, a global trait) reaches every test.
        sig { params(file: String, ranges: T::Array[LineRange], root: String).returns(T::Array[Seed]) }
        def factory_seeds(file, ranges, root)
          return [app_wide(file, root)] unless File.file?(file)

          factories = T.let([], T::Array[[Prism::CallNode, T::Array[String]]])
          calls(Prism.parse_file(file).value) do |call|
            names = symbols(call) if call.name == :factory && call.block
            factories << [call, names] if names && !names.empty?
          end
          names = T.let([], T::Array[String])
          lines(ranges).each do |l|
            outer = factories.select { |c, _| c.location.start_line <= l && l <= c.location.end_line }
                             .min_by { |c, _| c.location.start_line }
            return [app_wide(file, root)] unless outer

            o = outer[0].location
            factories.each { |c, ns| names.concat(ns) if o.start_line <= c.location.start_line && c.location.end_line <= o.end_line }
          end
          names.uniq!
          return [] if names.empty?

          n = names.map { |x| Regexp.escape(x) }.join("|")
          words = /\b(?:#{FACTORY_CALLS.join("|")})\b\(?\s*:(?:#{n})\b|\bfactory:\s*:(?:#{n})\b/
          [Seed.new(file: file, label: "factory #{names.map { |x| ":#{x}" }.join(", ")}", root: root, words: words)]
        end

        # schema_seeds reaches the tests of the tables a change to
        # db/schema.rb is in. The version line changes with every migration
        # and reaches nothing; a change outside any table reaches every test.
        sig { params(file: String, ranges: T::Array[LineRange], root: String).returns(T::Array[Seed]) }
        def schema_seeds(file, ranges, root)
          return [app_wide(file, root)] unless File.file?(file)

          tables = T.let([], T::Array[[Prism::CallNode, T::Array[String]]])
          define = T.let(nil, T.nilable(Integer))
          calls(Prism.parse_file(file).value) do |call|
            case call.name
            when :create_table, :change_table, :add_foreign_key, :add_index, :create_join_table
              tables << [call, strings(call)]
            when :define
              define ||= call.location.start_line
            end
          end
          found = T.let([], T::Array[String])
          lines(ranges).each do |l|
            next if l == define

            hit = tables.select { |c, _| c.location.start_line <= l && l <= c.location.end_line }
            return [app_wide(file, root)] if hit.empty?

            hit.each { |_, ts| found.concat(ts) }
          end
          found.uniq.map { |t| table_seed(file, t, root) }
        end

        sig { params(ranges: T::Array[LineRange]).returns(T::Array[Integer]) }
        def lines(ranges) = ranges.flat_map { |r| (r.begin..[r.end, r.begin].max).to_a }.uniq

        # calls yields every call in node's tree.
        sig { params(node: T.nilable(Prism::Node), blk: T.proc.params(call: Prism::CallNode).void).void }
        def calls(node, &blk)
          return if node.nil?

          blk.call(node) if node.is_a?(Prism::CallNode)
          node.compact_child_nodes.each { |c| calls(c, &blk) }
        end

        # symbols is a factory's name and its aliases: factory :user, aliases: [:author].
        sig { params(call: Prism::CallNode).returns(T::Array[String]) }
        def symbols(call)
          args = call.arguments&.arguments || []
          first = args.first
          return [] unless first.is_a?(Prism::SymbolNode)

          names = [first.unescaped]
          args.grep(Prism::KeywordHashNode).each do |h|
            h.elements.grep(Prism::AssocNode).each do |a|
              k = a.key
              next unless k.is_a?(Prism::SymbolNode) && k.unescaped == "aliases"

              v = a.value
              names.concat(v.elements.grep(Prism::SymbolNode).map(&:unescaped)) if v.is_a?(Prism::ArrayNode)
            end
          end
          names
        end

        # strings are the table names a schema call takes as its leading
        # arguments: create_table "users", add_foreign_key "orders", "users".
        sig { params(call: Prism::CallNode).returns(T::Array[String]) }
        def strings(call)
          (call.arguments&.arguments || []).take_while { |a| a.is_a?(Prism::StringNode) || a.is_a?(Prism::SymbolNode) }
                                           .first(2).map { |a| a.is_a?(Prism::StringNode) ? a.unescaped : T.cast(a, Prism::SymbolNode).unescaped }
        end
      end
    end
  end
end
