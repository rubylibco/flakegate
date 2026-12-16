# typed: true
# frozen_string_literal: true

module Flakegate
  module Driver
    # State finds shared state a test leaves changed after it ends: env vars,
    # globals, the app's class variables, class-level instance variables and
    # mutable constants, the clock, Rails' time zone, the I18n locale, the
    # working directory and database rows. State one test leaves behind is
    # what makes another fail only after it (Gyori et al., "Reliable Testing:
    # Detecting State-Polluting Tests", ISSTA 2015), so it is reported even
    # when every test passes. A Ruby-only check: Go's flakegate has none.
    #
    # A snapshot maps a name, such as ENV["API_URL"] or Cart.@@tax, to
    # [what to compare, how to show it, lazy]. A lazy name is one a first use
    # may set without it being a leak, as `@cache ||= {}` does: for those,
    # going from unset or nil to a value is not reported.
    module State
      # MAX_CHANGES caps how many changes are reported.
      MAX_CHANGES = 10
      # MAX_TABLES caps how many database tables are counted.
      MAX_TABLES = 200
      # SKIP_GLOBALS are globals Ruby, the test framework or flakegate set.
      SKIP_GLOBALS = %w[
        $stdin $stdout $stderr $DEBUG $VERBOSE $FILENAME $LOAD_PATH $LOADED_FEATURES $PROGRAM_NAME $SAFE $KCODE $_ $0
      ].freeze

      class << self
        # app_modules are the named modules defined in the project's own files,
        # outside its bundle and flakegate. Without Module#const_source_location
        # (before Ruby 2.7) there is no cheap way to tell, and it is empty.
        def app_modules
          return [] unless Object.respond_to?(:const_source_location)

          name_of = Module.instance_method(:name)
          ObjectSpace.each_object(Module).select do |m|
            name = name_of.bind(m).call
            name && !name.start_with?("Flakegate") && app_file?(source_of(name))
          end
        end

        # snapshot returns the state a test could leave changed; see State.
        def snapshot(modules)
          s = {}
          clock(s)
          s["Dir.pwd"] = [Dir.pwd, Dir.pwd.inspect, false]
          # Rails' Time.zone and I18n.locale, which neither flakegate nor sorbet loads.
          zone = Time.respond_to?(:zone) ? safe { Time.public_send(:zone) } : nil
          s["Time.zone"] = [zone.name, zone.name.inspect, false] if zone
          locale = Object.const_defined?(:I18n) ? safe { Object.const_get(:I18n).locale } : nil
          s["I18n.locale"] = [locale, locale.inspect, false] if locale
          # Only names, not values: env vars hold secrets, and the report may be a PR comment.
          ENV.each { |k, v| s["ENV[#{k.inspect}]"] = [v, "set", false] }
          global_variables.each do |g|
            name = g.to_s
            next if !name.match?(/\A\$[A-Za-z]\w*\z/) || SKIP_GLOBALS.include?(name)

            s[name] = value(safe { eval(name) }, true) # rubocop:disable Security/Eval
          end
          top_level_constants(s)
          modules.each { |m| module_state(s, m) }
          db_rows(s)
          s
        end

        # diff describes what changed from before to after, at most MAX_CHANGES.
        def diff(before, after)
          changes = []
          (before.keys | after.keys).each do |k|
            b = before[k]
            a = after[k]
            next if b && a && b[0] == a[0]

            if b.nil? || (b[2] && b[1] == "nil")
              next if a.nil? || a[2] # a first use set it, or it was not known before

              changes << (k.start_with?("ENV[") ? "#{k} was set" : "#{k} was set to #{a[1]}")
            elsif a.nil?
              changes << (k.start_with?("ENV[") ? "#{k} was removed" : "#{k} was removed (was #{b[1]})")
            elsif k.start_with?("ENV[")
              changes << "#{k} was changed"
            elsif b[1] == a[1]
              changes << "#{k} was changed in place (#{a[1]})"
            else
              changes << "#{k} changed from #{b[1]} to #{a[1]}"
            end
          end
          changes.first(MAX_CHANGES)
        end

        private

        # clock notes whether Time.now is frozen or moved off the real time,
        # which travel_to, freeze_time and Timecop do and must undo.
        def clock(s)
          off = Time.now.to_f - Process.clock_gettime(Process::CLOCK_REALTIME)
          frozen = 3.times.all? do
            t = Time.now
            sleep 0.001
            Time.now == t
          end
          s["Time.now"] = if frozen then ["frozen", "frozen", false]
                          elsif off.abs < 2 then ["real", "the real time", false]
                          else [off.round, "#{seconds(off.abs)} #{off.positive? ? "ahead" : "behind"}", false]
                          end
        end

        def seconds(s)
          if s >= 86_400 then "#{(s / 86_400).round} days"
          elsif s >= 3600 then "#{(s / 3600).round} hours"
          elsif s >= 60 then "#{(s / 60).round} minutes"
          else "#{s.round} seconds"
          end
        end

        # top_level_constants notes the mutable values of constants the project defines at the top level.
        def top_level_constants(s)
          return unless Object.respond_to?(:const_source_location)

          Object.constants.each do |c|
            next unless app_file?(safe { Object.const_source_location(c) })

            v = safe { Object.const_get(c) }
            s[c.to_s] = value(v, false) if mutable?(v)
          end
        end

        # module_state notes m's class variables, its own instance variables and its mutable constants.
        def module_state(s, m)
          name = Module.instance_method(:name).bind(m).call
          safe { m.class_variables(false) }.to_a.each do |v|
            s["#{name}.#{v}"] = value(safe { m.class_variable_get(v) }, true)
          end
          ivars = safe { m.instance_variables }.to_a
          texts = ivars.empty? ? [] : app_sources(m, name)
          ivars.each do |v|
            next unless own_ivar?(texts, v)

            s["#{name}.#{v}"] = value(safe { m.instance_variable_get(v) }, true)
          end
          safe { m.constants(false) }.to_a.each do |c|
            v = safe { m.const_get(c, false) }
            s["#{name}::#{c}"] = value(v, false) if mutable?(v)
          end
        end

        # db_rows counts the rows in each table, when the app uses ActiveRecord.
        # Rows a test creates inside a transaction are rolled back by the time it
        # ends, so a count that changed is rows created outside one.
        def db_rows(s)
          base = Object.const_defined?(:ActiveRecord) && safe { Object.const_get(:ActiveRecord).const_get(:Base) }
          return unless base && base.connected?

          conn = base.connection
          (conn.tables - %w[schema_migrations ar_internal_metadata]).first(MAX_TABLES).each do |t|
            n = conn.select_value("SELECT COUNT(*) FROM #{conn.quote_table_name(t)}").to_i
            s["rows in #{t}"] = [n, n.to_s, true] # counted only once connected: not known before is not a change
          end
        rescue StandardError
          nil
        end

        def mutable?(v)
          !v.frozen? && (v.is_a?(Hash) || v.is_a?(Array) || v.is_a?(String) || (defined?(::Set) && v.is_a?(::Set)))
        end

        # value is what to compare of v and how to show it: scalars by value;
        # collections by identity, size and contents; other objects by identity
        # and their scalar instance variables. Long strings are not shown, as
        # they may be secrets.
        def value(v, lazy)
          case v
          when nil, true, false, Numeric, Symbol
            [v, v.inspect, lazy]
          when String
            [v.dup, v.size <= 20 ? v.inspect : "a String of #{v.size} characters", lazy]
          when Hash, Array
            [[v.object_id, v.size, v.size <= 1000 ? safe { v.hash } : nil], "#{v.class.name} of #{v.size}", lazy]
          else
            cls = safe { Kernel.instance_method(:class).bind(v).call }
            fields = safe { v.instance_variables.first(20).map { |iv| scalar(v.instance_variable_get(iv)) } }
            [[v.__id__, fields], "a #{(cls && cls.name) || "object"}", lazy]
          end
        end

        def scalar(v)
          case v
          when nil, true, false, Numeric, Symbol then v
          when String then v.dup
          else v.__id__
          end
        end

        # own_ivar? reports whether a class-level instance variable is the
        # app's: its name appears in texts, the source of its module and of
        # the app's modules that one includes or extends (app_sources).
        # Frameworks set their own on the app's classes as they warm up
        # (ActiveRecord's @schema_loaded, @primary_key,
        # @attribute_methods_generated, @base_class on each model), and those
        # are not state a test left behind.
        def own_ivar?(texts, ivar)
          word = /\b#{Regexp.escape(ivar.to_s.delete_prefix("@"))}\b/
          texts.any? { |t| word.match?(t) }
        end

        # app_sources are the texts of the app's files that define m (named
        # name) and the modules in its ancestry and its singleton class's.
        def app_sources(m, name)
          name_of = Module.instance_method(:name)
          names = [name] + (safe { m.ancestors + m.singleton_class.ancestors } || []).map { |a| safe { name_of.bind(a).call } }
          names.compact.uniq.map do |n|
            loc = source_of(n)
            source_text(loc[0]) if app_file?(loc)
          end.compact
        end

        def source_text(path)
          (@source_text ||= {})[path] ||= (safe { File.read(path) } || "")
        end

        # source_of is the file and line a constant was first defined at, or nil.
        def source_of(name)
          safe { Object.const_source_location(name) }
        end

        # app_file? reports whether a source location is in the project, not in
        # its bundle or in flakegate.
        def app_file?(loc)
          path = loc && loc[0]
          return false unless path && path.start_with?(root)

          rel = path[root.size..-1]
          !(rel.start_with?("vendor/") || rel.include?("/gems/") || rel.include?("flakegate/driver/"))
        end

        def root
          @root ||= "#{Dir.pwd}/"
        end

        def safe
          yield
        rescue StandardError, NotImplementedError
          nil
        end
      end
    end
  end
end
