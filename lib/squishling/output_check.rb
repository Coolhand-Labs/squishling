# frozen_string_literal: true

module Squishling
  # Turns a model response into a typed result: parses it, validates it against the schema, and runs the
  # method's squish_validate check.
  class OutputCheck
    MAX_ERRORS = 20
    EMPTY = "response was empty"
    UNREPRESENTABLE = "response contained a value JSON can't represent (such as Infinity or invalid UTF-8)"

    def initialize(definition, receiver, inputs)
      @definition = definition
      @receiver = receiver
      @inputs = inputs
    end

    # Parses and validates a response: [typed result, [], fenced] when it passes, [nil or result, error Details, fenced]
    # otherwise. fenced is whether the reply came in a code fence that code_fence: true let through (see CodeFence), so
    # a caller can report it, whether or not the reply then passed. The judge's role skips squish_validate, which checks
    # the operation's output, not a verdict.
    def call(content, prompt, code_fence: false)
      unfenced = CodeFence.unwrap(content) if code_fence && content.is_a?(String) && content.valid_encoding?
      data, errors = parse(unfenced || content)
      fenced = !unfenced.nil?
      errors = InvalidOutputError::Detail.from(prompt.schema.validate(data), :schema) if errors.empty?
      return [nil, cap(errors), fenced] if errors.any?

      result = prompt.schema.build(data, squished: true)
      return [result, [], fenced] if prompt.role == :judge

      [result, cap(InvalidOutputError::Detail.from(rule_errors(result, prompt.schema), :validator)), fenced]
    end

    # The field rules' messages (see FieldValidation), then the squish_validate check's, for a typed result of schema.
    # Public for HardenedPath, which holds the hardened path's return to the same rules under both_paths.
    def rule_errors(result, schema)
      field_errors(result, schema.field_validators) + validator_errors(result)
    end

    private

    # An adapter may parse structured output itself (RubyLLM does) and leave the raw string when that fails, so
    # content is a Hash on success, or a String/nil when the model refused, was cut off, or
    # ignored the schema.
    def parse(content)
      return [nil, [parse_error(UNREPRESENTABLE)]] if content.is_a?(String) && !content.valid_encoding?
      return [nil, [parse_error(EMPTY)]] if content.nil? || (content.is_a?(String) && content.strip.empty?)

      data = content.is_a?(String) ? JSON.parse(content) : content
      representable?(data) ? [data, []] : [nil, [parse_error(UNREPRESENTABLE)]]
    rescue JSON::ParserError => e
      [nil, [parse_error("response was not valid JSON#{parse_position(e)}")]]
    end

    def parse_error(message) = InvalidOutputError::Detail.new(message, :parse)

    # JSON.parse turns an out-of-range number such as 1e400 into Infinity, and accepts invalid UTF-8 in a string.
    # Both can satisfy the schema but can't be serialized again (and the hardened path rejects them), so
    # they are invalid output.
    def representable?(data)
      JSON.generate(data)
      true
    rescue JSON::GeneratorError
      false
    end

    # A long output can fail the schema thousands of times over; every error goes into the retry message and
    # the log, so only the first few are kept.
    def cap(errors)
      return errors if errors.size <= MAX_ERRORS

      notice = "... and #{errors.size - MAX_ERRORS} more errors"
      errors.first(MAX_ERRORS) + [InvalidOutputError::Detail.new(notice, :squishling)]
    end

    # The parser's message quotes a snippet of the response, which must not reach error messages or logs
    # (the raw output lives only in InvalidOutputError#raw), so only the position is kept.
    def parse_position(error)
      position = error.message.strip.match(/ at line (\d+) column (\d+)\z/)
      position ? " (at line #{position[1]} column #{position[2]})" : ""
    end

    # Runs each field's validate: rule on its value, skipping a null one (an optional field left empty). Messages are
    # prefixed with the field name. A Proc runs against the instance, as squish_validate does.
    def field_errors(result, rules)
      rules.flat_map do |name, rule|
        value = result[name]
        next [] if value.nil?

        found = rule.is_a?(Proc) ? @receiver.instance_exec(value, **@inputs, &rule) : rule.call(value, **@inputs)
        normalize(found, "the validate: rule of #{name}", "rejected by its validate: rule").map do |message|
          "#{name}: #{message}"
        end
      end
    end

    # Runs the squish_validate check, if any. Exceptions it raises are the user's own and propagate as-is.
    def validator_errors(result)
      validator = @definition.validator
      return [] unless validator

      normalize(@receiver.instance_exec(result, **@inputs, &validator), "squish_validate",
        "the output was rejected by squish_validate")
    end

    # The messages a check's return value stands for: nil/true pass, false rejects, a String or Array of Strings (or a
    # validation result) lists them. what names the check in a bad-return error, rejection is the message for false.
    def normalize(value, what, rejection)
      case value
      when nil, true then []
      when false then [rejection]
      when String, Array then Array(value).flatten.compact.map(&:to_s).reject { |message| message.strip.empty? }
      else
        return contract_errors(value, rejection) if value.respond_to?(:success?) && value.respond_to?(:errors)

        raise ConfigurationError, "#{@definition.label}: #{what} must return nil, true, false, a String, " \
                                  "an Array of Strings, or a validation result, got #{value.class}"
      end
    end

    # A dry-validation style result: errors.to_h is { key => ["message", ...] }, nested for nested keys.
    def contract_errors(value, rejection)
      return [] if value.success?

      errors = value.errors
      errors = errors.to_h if !errors.is_a?(Array) && errors.respond_to?(:to_h)
      messages = errors.is_a?(Hash) ? flatten_messages(errors) : Array(errors).map(&:to_s)
      messages.empty? ? [rejection] : messages
    end

    def flatten_messages(errors, prefix = nil)
      errors.flat_map do |key, value|
        path = [prefix, key].compact.join(".")
        next flatten_messages(value, path) if value.is_a?(Hash)

        Array(value).map { |message| path.empty? ? message.to_s : "#{path} #{message}" }
      end
    end
  end
end
