# typed: strict
# frozen_string_literal: true

module Flakegate
  # Flags parses command-line flags the way Go's flag package does, so the
  # command takes the same flags as Go's flakegate: -name value, -name=value,
  # --name, and -name or -name=false for booleans. Parsing stops at the first
  # argument that is not a flag, or after "--".
  class Flags
    extend T::Sig

    # Error is a bad command line; the message says what was wrong.
    class Error < StandardError; end

    # Help is raised for -h or -help, after the usage was printed.
    class Help < StandardError; end

    Value = T.type_alias { T.any(String, Integer, Float, T::Boolean) }

    # Flag is one defined flag.
    class Flag < T::Struct
      const :name, String
      const :kind, Symbol # :string, :int, :duration or :bool
      const :default, T.any(String, Integer, Float, T::Boolean)
      const :usage, String
    end

    sig { returns(T::Array[String]) }
    attr_reader :args # the arguments left after the flags

    sig { params(name: String, err: T.any(IO, StringIO)).void }
    def initialize(name, err)
      @name = name
      @err = err
      @flags = T.let({}, T::Hash[String, Flag])
      @values = T.let({}, T::Hash[String, Value])
      @args = T.let([], T::Array[String])
    end

    sig { params(name: String, kind: Symbol, default: Value, usage: String).void }
    def define(name, kind, default, usage)
      @flags[name] = Flag.new(name: name, kind: kind, default: default, usage: usage)
    end

    sig { params(name: String).returns(Value) }
    def [](name) = @values.fetch(name) { T.must(@flags[name]).default }

    sig { params(name: String).returns(String) }
    def string(name) = T.cast(self[name], String)

    sig { params(name: String).returns(Integer) }
    def int(name) = T.cast(self[name], Integer)

    sig { params(name: String).returns(Float) }
    def duration(name) = T.cast(self[name], Float)

    sig { params(name: String).returns(T::Boolean) }
    def bool(name) = T.cast(self[name], T::Boolean)

    # parse reads the flags in argv. On a bad flag it prints the problem and
    # the usage, and raises Error; on -h it prints the usage and raises Help.
    sig { params(argv: T::Array[String]).void }
    def parse(argv)
      rest = argv.dup
      until rest.empty?
        arg = T.must(rest.first)
        break if arg == "-" || !arg.start_with?("-")

        rest.shift
        break if arg == "--"

        name, value = arg.sub(/\A--?/, "").split("=", 2)
        name = name.to_s
        if %w[h help].include?(name) && !@flags.key?(name)
          usage
          raise Help
        end
        flag = @flags[name]
        fail!("flag provided but not defined: -#{name}") unless flag
        if flag.kind == :bool
          value ||= "true"
        elsif value.nil?
          fail!("flag needs an argument: -#{name}") if rest.empty?
          value = rest.shift
        end
        @values[name] = convert(flag, value.to_s)
      end
      @args = rest
    end

    # usage prints the flags as Go's flag.PrintDefaults does.
    sig { void }
    def usage
      @err.puts "Usage of #{@name}:"
      @flags.keys.sort.each do |name|
        f = T.must(@flags[name])
        type = { string: " string", int: " int", duration: " duration", bool: "" }.fetch(f.kind)
        default = case f.kind
                  when :string then f.default == "" ? "" : " (default #{f.default.to_s.inspect})"
                  when :duration then " (default #{Format.duration(T.cast(f.default, Float))})"
                  when :bool then f.default == true ? " (default true)" : ""
                  else f.default == 0 ? "" : " (default #{f.default})"
                  end
        @err.puts "  -#{name}#{type}"
        @err.puts "    \t#{f.usage}#{default}"
      end
    end

    private

    sig { params(flag: Flag, value: String).returns(Value) }
    def convert(flag, value)
      case flag.kind
      when :int then Integer(value, 10)
      when :duration then Format.parse_duration(value)
      when :bool
        { "true" => true, "1" => true, "t" => true, "false" => false, "0" => false, "f" => false }.fetch(value.downcase) do
          raise ArgumentError
        end
      else value
      end
    rescue ArgumentError
      fail!("invalid value #{value.inspect} for flag -#{flag.name}")
    end

    sig { params(message: String).returns(T.noreturn) }
    def fail!(message)
      @err.puts message
      usage
      raise Error, message
    end
  end
end
