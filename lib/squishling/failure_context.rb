# frozen_string_literal: true

module Squishling
  # What the LLM is told when a call reaches it because the hardened path failed it: the hardened path's own result and
  # what was wrong with it (a return the schema or squish_validate rejected, see HardenedPath), or why a guard kept the
  # call away from it (see Guards). It goes in the first user message, ahead of the input, as the top-level keys
  # "hardened_failure_messages" and "hardened_failure_result" of the JSON body (so every sanitizer sees them) under a
  # short note. The system prompt stays the same as on any other call of the class, so prompt caching holds.
  #
  # On by default. `squish_failure_context false` in a class (or `config.failure_context = false`) sends none of it, and
  # a class's setting wins over the configuration's.
  #
  # The result's keys are sent as they are, off by default: a sanitizer is offered the values, never the keys (keys are
  # schema, not data), and a rejected draft's unknown keys are often what the model most needs to see. A class whose
  # hardened path can key a result on its input (`{ row => 1 }`) says `squish_failure_context mask_keys: true` (or
  # `config.failure_context_mask_keys = true`), and every key its result's schema doesn't declare is sent as `[key]`
  # (see KeyMask).
  module FailureContext
    DEFAULT_MAX_RESULT_CHARS = 4_000
    DEFAULT_MAX_MESSAGES = 20
    # How many containers deep a result may nest to be sent: JSON's limit of 100 less the one the body wraps it in (see
    # Payload::Normalizer). A cyclic result exceeds it.
    MAX_DEPTH = 99

    # The start of every note, so a message that carries one can be told apart (see .strip).
    NOTE_START = "This operation's hardened implementation (the code written for it)"
    # When the hardened path ran and its result was not accepted.
    NOTE = <<~NOTE.strip
      #{NOTE_START} ran first on this input, and its result was not accepted. "hardened_failure_messages" says what was
      wrong with it, and "hardened_failure_result", when present, is what it returned. Treat that result as a hint, not as
      the answer. Respond with a corrected result.
    NOTE
    # When a guard kept the call from the hardened path.
    GUARD_NOTE = <<~NOTE.strip
      #{NOTE_START} was not used on this input: a guard sent the input to you instead. "hardened_failure_messages" says
      why. Respond with the result the operation calls for.
    NOTE
    # Added to NOTE when the class's own source was appended to the system prompt.
    SOURCE_NOTE = "Its source, or the code around it, is included in the system prompt."
    SOURCE_TYPES = [Module, Method, UnboundMethod].freeze

    # The keys of the JSON body that carry it (see Failure#to_h).
    KEYS = %w[hardened_failure_messages hardened_failure_result].freeze

    # What one call is told. result is the hardened path's return as JSON data (nil when it isn't plain data, or when
    # the path never ran); ran is whether the hardened path ran.
    Failure = Data.define(:messages, :result, :ran) do
      # The keys of the JSON body, messages first.
      def to_h = { hardened_failure_messages: messages, hardened_failure_result: result }.compact

      def note(definition)
        return GUARD_NOTE unless ran

        FailureContext.source?(definition) ? "#{NOTE} #{SOURCE_NOTE}" : NOTE
      end
    end

    # The macro a class uses to decide for itself. Included in Squishling::ClassMethods.
    module ClassMethods
      # Whether the LLM is told why the hardened path failed it (see FailureContext): what the hardened path returned
      # and what was wrong with it, or which guard kept the call from it. On unless config.failure_context says
      # otherwise; `false` sends none of it from this class, and `true` sends it whatever the config says:
      #   squish_failure_context false
      #
      # `mask_keys: true` also replaces each key of the hardened path's result that the output schema doesn't declare
      # with `[key]` (`[key 2]`, ... when a level holds several), for a class whose hardened path can build a key from
      # its input; `false` sends them as they are whatever the config says:
      #   squish_failure_context mask_keys: true
      def squish_failure_context(enabled = nil, mask_keys: nil)
        if enabled.nil? && mask_keys.nil?
          raise ConfigurationError, "#{self} squish_failure_context needs true, false, or mask_keys:"
        end

        squishling_set_failure_context(:@squishling_failure_context, "squish_failure_context", enabled)
        squishling_set_failure_context(:@squishling_failure_context_mask_keys, "squish_failure_context mask_keys:",
          mask_keys)
      end

      # true, false, or nil (defer to config.failure_context), from the class or its nearest ancestor.
      def squishling_failure_context
        squishling_lookup(:@squishling_failure_context)
      end

      # true, false, or nil (defer to config.failure_context_mask_keys), from the class or its nearest ancestor.
      def squishling_failure_context_mask_keys
        squishling_lookup(:@squishling_failure_context_mask_keys)
      end

      private

      def squishling_set_failure_context(ivar, name, value)
        instance_variable_set(ivar, Configuration.boolean!("#{self} #{name}", value)) unless value.nil?
      end
    end

    # What a Definition holds of it. Included in Definition.
    module Carrier
      # What a call that the LLM answers because the hardened path failed it is told (a Failure), or nil.
      attr_reader :hardened_failure

      # This definition for such a call: it tells the LLM why. The same definition when there is nothing to tell.
      def with_hardened_failure(failure)
        return self unless failure

        dup.tap { |copy| copy.instance_variable_set(:@hardened_failure, failure) }
      end

      # This definition for a call the guard routed to the LLM (see Guards), telling it so when the class sends it.
      def guarded(guard)
        with_hardened_failure(FailureContext.guarded(klass, guard))
      end
    end

    # The settings Configuration carries (mixed into it).
    module Settings
      # Whether a hardened failure is sent to the LLM (see FailureContext). true by default; a class decides for itself
      # with `squish_failure_context`.
      def failure_context = @failure_context.nil? || @failure_context

      # The most of the hardened path's result sent, as JSON text; a longer one is cut. nil resets the default.
      def failure_context_max_result_chars = @failure_context_max_result_chars || DEFAULT_MAX_RESULT_CHARS

      # Whether the hardened path's result is sent with the keys its output schema doesn't declare replaced by `[key]`
      # (see KeyMask). false by default; a class decides for itself with `squish_failure_context mask_keys:`.
      def failure_context_mask_keys = @failure_context_mask_keys || false

      # The most messages sent; the rest are summarized in one line.
      def failure_context_max_messages = @failure_context_max_messages || DEFAULT_MAX_MESSAGES

      def failure_context=(enabled)
        @failure_context = boolean!(:failure_context, enabled)
      end

      def failure_context_mask_keys=(enabled)
        @failure_context_mask_keys = boolean!(:failure_context_mask_keys, enabled)
      end

      def failure_context_max_result_chars=(limit)
        @failure_context_max_result_chars = positive_or_nil(limit, "failure_context_max_result_chars")
      end

      def failure_context_max_messages=(limit)
        @failure_context_max_messages = positive_or_nil(limit, "failure_context_max_messages")
      end
    end

    class << self
      # Whether this class sends it: its own setting (or its nearest ancestor's), else the configuration's.
      def sends?(klass)
        [klass.squishling_failure_context, Squishling.config.failure_context].find { |on| !on.nil? }
      end

      # Whether this class masks the keys of the result it sends: its own setting (or its nearest ancestor's), else the
      # configuration's.
      def masks_keys?(klass)
        [klass.squishling_failure_context_mask_keys, Squishling.config.failure_context_mask_keys].find { |on| !on.nil? }
      end

      # The failure of a hardened return an InvalidOutputError rejected, or nil when the definition's class sends none.
      def rejected(definition, error)
        return unless sends?(definition.klass)

        data = plain(error.raw)
        return masked(definition.result_schema, error, data) if masks_keys?(definition.klass)

        Failure.new(messages: messages(error.error_details.map(&:message)), result: result(data), ran: true)
      end

      # The failure of a guard that sent the call to the LLM, or nil when the class sends none or the guard has nothing
      # to say (a block does not: only the built-in guards describe themselves, see Guards.message).
      def guarded(klass, guard)
        message = sends?(klass) && Guards.message(guard)
        message && Failure.new(messages: [message], result: nil, ran: false)
      end

      # The note that opens the first user message.
      def note(definition) = definition.hardened_failure.note(definition)

      # message without the note that opens it (see Invoker::Prompt#message), for what reads the JSON body back.
      def strip(message)
        message.start_with?(NOTE_START) ? message.sub(/\A.*?\n\n(?=\{)/m, "") : message
      end

      # Whether the class appended its own source to the purpose, which the note then says is there. Only a Module,
      # Method or UnboundMethod counts: a Proc is not run to find out.
      def source?(definition)
        Appendices.resolve(definition.append_to_purpose).any? do |item|
          SOURCE_TYPES.any? { |type| item.is_a?(type) }
        end
      end

      private

      def messages(all)
        max = Squishling.config.failure_context_max_messages
        return all if all.size <= max

        all.first(max) + ["... and #{all.size - max} more messages"]
      end

      # The result's own plain data (a typed result by its to_h), or nil when it is not a Hash or an Array made of plain
      # data all the way down: an arbitrary object would be serialized by its own to_json, which the developer never
      # named.
      def plain(raw)
        data = raw.is_a?(Result::Instance) ? raw.to_h : raw
        data if (data.is_a?(Hash) || data.is_a?(Array)) && plain?(data, 0)
      end

      # The result as JSON data, or its first characters when it is large. nil when it isn't plain data, and when it
      # can't be represented.
      def result(data)
        return unless data

        json = JSON.generate(data)
        limit = Squishling.config.failure_context_max_result_chars
        json.size > limit ? "#{json[0, limit]}..." : JSON.parse(json)
      rescue StandardError # best-effort context: a result that can't be serialized is left out, not raised from here
        nil
      end

      # The failure with the keys the schema doesn't declare masked (see KeyMask), in the result and in the schema's
      # messages, which quote the JSON pointer of a key (an undeclared one, say): each is read again from the return as
      # it was, and says where in the masked result it sits instead, and what it says is what the schema said. A return
      # that isn't plain data can't be masked, so its schema messages become one that names no key. The developer's own
      # messages are theirs.
      def masked(schema, error, data)
        mask = KeyMask.new(schema.json_schema)
        json = jsonified(data)
        shown = json && mask.call(json)
        Failure.new(messages: messages(masked_messages(error, schema, json, mask)), result: result(shown), ran: true)
      end

      # data with string keys, as JSON reads it, or nil when it can't be written as JSON (a NaN, or keys that collide).
      def jsonified(data)
        JSON.parse(JSON.generate(data)) if data
      rescue StandardError # best-effort context, like #result
        nil
      end

      def masked_messages(error, schema, json, mask)
        from_schema, others = error.error_details.partition(&:model_derived?)
        kept = others.map(&:message)
        return from_schema.map(&:message) + kept unless from_schema.any? && (json || keyed?(error.raw))

        pointed(schema, json, mask) + kept
      end

      def pointed(schema, json, mask)
        texts = json ? schema.validation_errors(json).map { |text, pointer| mask.message(text, pointer) } : []
        texts.empty? ? [KeyMask::UNREADABLE] : texts.uniq
      end

      def keyed?(raw) = raw.is_a?(Hash) || raw.is_a?(Array) || raw.is_a?(Result::Instance)

      # Whether value is JSON data all the way down, within MAX_DEPTH containers.
      def plain?(value, depth)
        return scalar?(value) unless value.is_a?(Hash) || value.is_a?(Array)

        depth < MAX_DEPTH && members(value).all? { |member| plain?(member, depth + 1) }
      end

      # A Hash's keys and values, or an Array's items.
      def members(container) = container.is_a?(Hash) ? container.flatten : container

      def scalar?(value)
        case value
        when String, Symbol, Numeric, true, false, nil then true
        else false
        end
      end
    end
  end
end
