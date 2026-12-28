# frozen_string_literal: true

module Squishling
  # Guards decide, before the hardened path runs, whether a call should go to the LLM instead. A guard is a callable
  # that gets the method's inputs as keywords (a squish_when block is one) and is truthy when the call should go to the
  # LLM. They stack: `squish_when` declarations in one class all apply, in order, and the first truthy one routes the
  # call.
  #
  #   squish_when Guards.blank(:document)
  #   squish_when Guards.unrecognized_lines(:document, known: [/\AInvoice #/, /\ATotal: /])
  #   squish_when { |vendor:, **| !HARDENED_VENDORS.include?(vendor) }
  #
  # The built-ins read one named input. They never put the input's value in an error or a log line.
  module Guards
    # Whitespace only (or nothing), by Unicode rather than ASCII space.
    BLANK = /\A[[:space:]]*\z/
    # What ends a line: \n, \r\n, and the other breaks a person could use (a lone \r, \v, \f, NEL, U+2028, U+2029).
    LINE_BREAK = /\r\n|[\n\r\v\f\u0085\u2028\u2029]/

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
      end

      # The name the debug log gives the guard that sent a call to the LLM.
      def label = "#{self.class.name.split('::').last.gsub(/([a-z])([A-Z])/, '\1_\2').downcase} #{input.inspect}"

      # Messages for how the guard can't work on the method's inputs. open: any keyword may be an input.
      def problems(names, open)
        return [] if open || names.include?(input)

        ["guard #{label} reads #{input}:, which is not an input of the method (inputs: #{names.join(', ')})"]
      end
    end

    # Truthy when the input is nil or only whitespace.
    class Blank < Base
      def initialize(input)
        super(input, "Guards.blank")
        freeze
      end

      private

      # Text that isn't valid in its encoding can't be read as blank, so it goes to the LLM rather than raising.
      def fires?(value)
        value.nil? || (value.is_a?(String) && (!value.valid_encoding? || value.match?(BLANK)))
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

      def fires?(value)
        return true unless value.is_a?(String) && value.valid_encoding?

        value.split(LINE_BREAK).any? { |line| !blank?(line) && known.none? { |pattern| line.match?(pattern) } }
      end

      def blank?(line) = line.match?(BLANK)
    end

    module_function

    def blank(input) = Blank.new(input)

    def unrecognized_lines(input, known:) = UnrecognizedLines.new(input, known:)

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

    def input_name(input, where)
      return input.to_sym if input.is_a?(Symbol) || (input.is_a?(String) && !input.empty?)

      raise ConfigurationError, "#{where} takes the input's name as a Symbol, got #{Appendices.describe(input)}"
    end

    # The Regexps a known: gives: one Regexp, an Array of them, or a Hash of name to Regexp (its values), so a parser's
    # own table of line patterns can be passed as it is. Frozen, and a copy: later changes to the caller's list don't
    # reach the guard.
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

      bad = list.index { |pattern| !pattern.is_a?(Regexp) }
      raise ConfigurationError, "#{where} must hold only Regexp, but position #{bad + 1} is not one" if bad

      list.dup.freeze
    end
  end
end
