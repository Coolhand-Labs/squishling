# frozen_string_literal: true

module Squishling
  # Guards decide, before the hardened path runs, whether a call should go to the LLM instead. A guard is a callable
  # that gets the method's inputs as keywords (a squish_when block is one) and is truthy when the call should go to the
  # LLM. They stack: `squish_when` declarations in one class all apply, in order, and the first truthy one routes the
  # call.
  #
  #   squish_when Guards.unrecognized_lines(:document, known: [/\AInvoice #/, /\ATotal: /])
  #   squish_when { |vendor:, **| !HARDENED_VENDORS.include?(vendor) }
  #
  # The built-ins (unrecognized_lines, unknown_keys, violates, unexpected_type) read one named input. They never put
  # the input's value in an error or a log line.
  module Guards
    # Whitespace only (or nothing), by Unicode rather than ASCII space.
    BLANK = /\A[[:space:]]*\z/
    # What ends a line: \n, \r\n, and the other breaks a person could use (a lone \r, \v, \f, NEL, U+2028, U+2029).
    LINE_BREAK = /\r\n|[\n\r\v\f\u0085\u2028\u2029]/
    # Seconds one `known:` pattern may spend on one line. Ruby matches most patterns in linear time, but a backreference
    # can still take exponential time on a hostile line, so every pattern a guard holds is a copy with this timeout
    # (unless it already has its own, or the app's `Regexp.timeout` is shorter when the guard is declared). A pattern
    # that runs out of time fails closed: the call goes to the LLM. The limit is per pattern and per line, not per call.
    MATCH_TIMEOUT = 1.0

    # A built-in guard: reads one named input and says whether the call should go to the LLM.
    class Base
      attr_reader :input

      def initialize(input, where)
        @input = Guards.input_name(input, where)
      end

      # A String whose encoding the guard's patterns can't be compared with (UTF-16, binary against a non-ASCII
      # pattern) can't be read, so the call goes to the LLM rather than raising.
      def call(**inputs)
        fires?(inputs[input])
      rescue Encoding::CompatibilityError
        true
      rescue Regexp::TimeoutError
        Squishling.config.logger&.warn("[Squishling] guard #{label} ran out of time matching a known: pattern; " \
                                       "the call goes to the LLM")
        true
      end

      # What the LLM is told when this guard sent the call to it: the input's name, never its value.
      def failure_message
        "#{input}: #{objection}"
      end

      # What this guard objects to, in general terms (never a value). Each built-in says its own.
      def objection
        raise NotImplementedError, "#{self.class} must say what it objects to"
      end
      private :objection

      # The name the debug log gives the guard that sent a call to the LLM.
      def label
        kind = self.class.ancestors.find(&:name).name.split("::").last.gsub(/([a-z])([A-Z])/, '\\1_\\2').downcase
        "#{kind} #{input.inspect}"
      end

      # Messages for how the guard can't work on the method's inputs. open: any keyword may be an input.
      def problems(names, open)
        return [] if open || names.include?(input)

        ["guard #{label} reads #{input}:, which is not an input of the method (inputs: #{names.join(', ')})"]
      end
    end

    # Truthy when any non-blank line of the input matches none of the known patterns. An input that isn't a String,
    # or isn't valid in its encoding, is truthy too, so the guard fails closed.
    class UnrecognizedLines < Base
      attr_reader :known

      def initialize(input, known:)
        super(input, "Guards.unrecognized_lines")
        @known = Guards.patterns(known, "Guards.unrecognized_lines known:")
        freeze
      end

      private

      def objection = "a line matches none of the known patterns, or the input is not readable text"

      def fires?(value)
        return true unless value.is_a?(String) && value.valid_encoding?

        value.split(LINE_BREAK).any? { |line| !blank?(line) && known.none? { |pattern| line.match?(pattern) } }
      end

      def blank?(line) = line.match?(BLANK)
    end

    # Truthy when a Hash input has a key that isn't in known. Keys compare as Strings, so :total and "total" are one
    # name. An input that isn't a Hash, or a key that isn't a Symbol or String, is truthy too: the guard fails closed.
    class UnknownKeys < Base
      attr_reader :known

      def initialize(input, known:)
        super(input, "Guards.unknown_keys")
        @known = Guards.key_names(known, "Guards.unknown_keys known:")
        freeze
      end

      private

      def objection = "a key is not one of the known keys, or the input is not a Hash"

      def fires?(value)
        return true unless Hash === value # rubocop:disable Style/CaseEquality -- is_a? raises on a BasicObject

        value.keys.any? { |key| !(key.is_a?(Symbol) || key.is_a?(String)) || !known.include?(key.to_s) }
      end
    end

    # Truthy when the input's value isn't one of the allowed ones, a missing input and nil included unless nil is
    # allowed. allowed is an Array (compared with ==), a Set (eql?), or a Range (cover?).
    class Violates < Base
      attr_reader :allowed

      def initialize(input, allowed:)
        super(input, "Guards.violates")
        @allowed = Guards.allowed_values(allowed, "Guards.violates allowed:")
        freeze
      end

      private

      def objection = "the value is not one of the allowed values"

      # A value that can't be looked up or compared (a BasicObject in a Set, a String Range) isn't an allowed one.
      def fires?(value)
        !allows?(value)
      rescue NoMethodError, TypeError, ArgumentError
        true
      end

      # A Range is checked with cover?, which doesn't raise on an endless Range. A Range value isn't a member of it.
      def allows?(value)
        return allowed.include?(value) unless allowed.is_a?(Range)

        !(Range === value) && allowed.cover?(value) # rubocop:disable Style/CaseEquality -- is_a? raises on a BasicObject
      end
    end

    # Truthy when the input isn't an instance of any of the types (nil included, unless NilClass is one of them).
    class UnexpectedType < Base
      attr_reader :types

      def initialize(input, types)
        super(input, "Guards.unexpected_type")
        @types = Guards.type_list(types, "Guards.unexpected_type")
        freeze
      end

      private

      def objection = "the value is not one of the expected types (#{types.join(', ')})"

      # === rather than is_a?, which a BasicObject input doesn't have.
      def fires?(value) = types.none? { |type| type === value } # rubocop:disable Style/CaseEquality
    end

    module_function

    def unrecognized_lines(input, known:) = UnrecognizedLines.new(input, known:)

    def unknown_keys(input, known:) = UnknownKeys.new(input, known:)

    def violates(input, allowed:) = Violates.new(input, allowed:)

    def unexpected_type(input, *types) = UnexpectedType.new(input, types)

    # The guards a declaration gives, as an Array, or nil to inherit and [] for false (none, whatever the class
    # declares). A callable, or an Array of them. where names the declaration in errors.
    def normalize(value, where)
      return value if value.nil?
      return [] if value == false

      list = value.is_a?(Array) ? value : [value]
      raise ConfigurationError, "#{where} needs a guard, a block, or false, got an empty Array" if list.empty?

      list.each_with_index { |guard, index| check_callable(guard, where, list.size > 1 ? index + 1 : nil) }
      list.dup.freeze
    end

    def check_callable(guard, where, position)
      return if guard.respond_to?(:call)

      raise ConfigurationError, "#{where} must be callable (or false), got #{Appendices.describe(guard)}" \
                                "#{" at position #{position}" if position}"
    end

    # Whether the guard sends this call to the LLM. A Proc runs against the receiver, as squish_when always has; any
    # other callable is called with the inputs. What it raises is the developer's own and propagates.
    def fires?(guard, receiver, inputs)
      guard.is_a?(Proc) ? receiver.instance_exec(**inputs, &guard) : guard.call(**inputs)
    end

    # The guard as a Proc, whose parameters say what keywords it takes (for Squishling.verify, which never calls it).
    def keyword_proc(guard)
      return guard if guard.is_a?(Proc)

      (guard.is_a?(Method) ? guard : guard.method(:call)).to_proc
    end

    # What the debug log says about the guard that routed a call, never the input. A challenger's squish: gives true.
    def reason(guard)
      case guard
      when Base then "guard: #{guard.label}"
      when Proc then "guard: squish_when block (#{guard.source_location&.join(':') || 'unknown'})"
      when true, nil then "experiment challenger squish:"
      else "guard: #{guard.class}"
      end
    end

    # What the LLM is told about the guard that routed a call (see FailureContext), never the input: a built-in
    # describes itself, anything else (a block, a callable) has nothing to say.
    def message(guard)
      guard.failure_message if guard.is_a?(Base)
    end

    def input_name(input, where)
      return input.to_sym if input.is_a?(Symbol) || (input.is_a?(String) && !input.empty?)

      raise ConfigurationError, "#{where} takes the input's name as a Symbol, got #{Appendices.describe(input)}"
    end

    # The Regexps a known: gives: one Regexp, an Array of them, or a Hash of name to Regexp (its values), so a parser's
    # own table of line patterns can be passed as it is. Frozen, and a copy: later changes to the caller's list don't
    # reach the guard, and a pattern without a timeout of its own is copied with MATCH_TIMEOUT.
    def patterns(known, where)
      list = case known
             when Regexp then [known]
             when Hash then known.values
             else known
      end
      unless list.is_a?(Array) && !list.empty?
        raise ConfigurationError,
          "#{where} must be a Regexp, a non-empty Array of Regexp, or a non-empty Hash of Regexp, " \
          "got #{list.respond_to?(:empty?) && list.empty? ? 'an empty one' : Appendices.describe(known)}"
      end

      checked = check_items(list, where, "Regexp") { |pattern| pattern.is_a?(Regexp) }
      checked.map { |pattern| with_timeout(pattern) }.freeze
    end

    # The pattern, or a frozen copy that stops matching after MATCH_TIMEOUT, or after the app's own `Regexp.timeout`
    # when that is shorter (a Regexp's own timeout beats the global one, so the copy has to carry the shorter).
    def with_timeout(pattern)
      return pattern if pattern.timeout

      Regexp.new(pattern, timeout: match_timeout).freeze
    end

    # Seconds a pattern may spend on one string: MATCH_TIMEOUT, or the app's `Regexp.timeout` when that is shorter.
    def match_timeout = [Regexp.timeout, MATCH_TIMEOUT].compact.min

    # The key names a known: gives (an Array, a Set, or a Hash, whose keys are used, so a parser's own table of fields
    # can be passed as it is), as frozen Strings.
    def key_names(known, where)
      list = known.is_a?(Hash) ? known.keys : known
      list = list.to_a if list.is_a?(Set)
      unless list.is_a?(Array) && !list.empty?
        raise ConfigurationError,
          "#{where} must be a non-empty Array, Set, or Hash of names, got #{Appendices.describe(known)}"
      end

      check_items(list, where, "Symbols or Strings") { |name| name.is_a?(Symbol) || name.is_a?(String) }
        .map { |name| -name.to_s }.freeze
    end

    # The values an allowed: gives: a non-empty Array or Set (a frozen copy), or a Range.
    def allowed_values(allowed, where)
      return allowed if allowed.is_a?(Range)

      unless (allowed.is_a?(Array) || allowed.is_a?(Set)) && !allowed.empty?
        raise ConfigurationError,
          "#{where} must be a non-empty Array or Set, or a Range, got #{Appendices.describe(allowed)}"
      end

      copy = allowed.map { |value| frozen_copy(value) }
      allowed.is_a?(Set) ? Set.new(copy).freeze : copy.freeze
    end

    # The value, or a frozen copy of a String that someone could still change in place.
    def frozen_copy(value) = value.is_a?(String) && !value.frozen? ? value.dup.freeze : value

    # The Classes or Modules an unexpected_type gives, as a frozen list.
    def type_list(types, where)
      raise ConfigurationError, "#{where} needs at least one Class or Module" if types.empty?

      check_items(types, where, "Classes or Modules") { |type| type.is_a?(Module) }
    end

    # A frozen copy of the list, once every item passes the block; else a ConfigurationError naming the position.
    def check_items(list, where, kind)
      bad = list.index { |item| !yield(item) }
      raise ConfigurationError, "#{where} must hold only #{kind}, but position #{bad + 1} is not one" if bad

      list.dup.freeze
    end
  end
end
