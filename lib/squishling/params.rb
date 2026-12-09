# frozen_string_literal: true

module Squishling
  # Generation params (temperature, thinking, max_output_tokens, top_p, ...) layered config -> class -> method.
  module Params
    THINKING_KEYS = %i[effort budget display].freeze

    # The reserved-key collections hold lowercase match keys (a param's key is lowercased before it is looked up, so
    # `systemInstruction` below is stored as `systeminstruction`). Only ASCII letters fold: a spelling that differs
    # by anything else (a separator, whitespace, or a Unicode case variant such as U+017F) is a different key here.
    def self.match_keys(keys) = keys.to_set { |key| key.downcase(:ascii) }.freeze
    private_class_method :match_keys

    # Request keys Squishling or the adapter own. Provider params are merged into the request alongside what the
    # adapter builds, so these would silently replace the model, the conversation, or the strict output format.
    # preset is Perplexity's: a preset replaces the model and its instructions (ruby_llm's Perplexity agent merges it
    # before the provider options, so a param would win).
    RESERVED_KEYS = match_keys(%i[
      model messages input inputs instructions contents system system_instruction systemInstruction cachedContent
      cached_content stream stream_options store include response_format text output_config outputConfig tools
      tool_choice toolConfig tool_config schema functions function_call preset conversation previous_response_id prompt
      output_format
    ])

    # Some protocols carry the structured-output format (or tool selection) inside a container that is
    # itself allowed, because it also holds ordinary settings (Gemini's topK, Mistral's top_p, ...). RubyLLM
    # deep-merges provider options, so these nested keys would override the strict format just like the
    # top-level ones. Re-check each protocol's render_payload (ruby_llm protocols/*/chat.rb) on every
    # ruby_llm upgrade (the RubyLLM adapter is where they matter).
    GENERATION_CONFIG_RESERVED_KEYS = match_keys(%i[
      responseMimeType response_mime_type responseSchema response_schema responseJsonSchema response_json_schema
      response_format tools tool_choice toolConfig tool_config
    ])
    COMPLETION_ARGS_RESERVED_KEYS = match_keys(%i[response_format tools tool_choice])
    NESTED_RESERVED_KEYS = {
      generationConfig: GENERATION_CONFIG_RESERVED_KEYS, # Gemini
      generation_config: GENERATION_CONFIG_RESERVED_KEYS, # Gemini Interactions
      completion_args: COMPLETION_ARGS_RESERVED_KEYS # Mistral Conversations
    }.transform_keys { |key| key.downcase(:ascii) }.freeze

    module_function

    # Validates and symbolizes one layer. nil values are kept so a layer can unset an inherited key.
    def normalize(params, label)
      raise ConfigurationError, "#{label} must be a Hash, got #{params.class}" unless params.is_a?(Hash)

      params = params.transform_keys { |key| symbolize(key, label) }
      reject_reserved!(params, RESERVED_KEYS, label, "; use model:/provider:/output_schema")
      reject_nested_reserved!(params, label)
      params[:thinking] = normalize_thinking(params[:thinking], label) unless params[:thinking].nil?
      params.freeze
    end

    # Raises when params sets any of the keys Squishling owns. keys holds lowercase match keys (see match_keys).
    # hint is appended inside the parenthetical.
    def reject_reserved!(params, keys, label, hint = "")
      reserved = reserved_keys(params, keys)
      return if reserved.empty?

      raise ConfigurationError, "#{label}: #{reserved.join(', ')} can't be set through params " \
                                "(controlled by Squishling and the adapter#{hint})"
    end

    # A key as a UTF-8 Symbol. A String in another encoding (UTF-16, say) would otherwise make a Symbol that no reserved
    # name equals, though the JSON sent to the provider spells it the same.
    def symbolize(key, label)
      raise ConfigurationError, "#{label}: a param key must be a String or Symbol, got #{key.class}" unless
        key.is_a?(String) || key.is_a?(Symbol)

      key.to_s.encode(Encoding::UTF_8).to_sym
    rescue EncodingError
      raise ConfigurationError, "#{label}: a param key must be valid in an encoding that converts to UTF-8"
    end

    # Match protocol names case-insensitively, preserving the caller's spelling for diagnostics and delivery. A key that
    # can't be read as UTF-8 matches nothing here: normalize refuses it at the top level, and JSON can't send it.
    def reserved_keys(params, keys)
      params.each_key.select { |key| keys.include?(match_name(key)) }
    end

    def match_name(key)
      return unless key.is_a?(String) || key.is_a?(Symbol)

      key.to_s.encode(Encoding::UTF_8).downcase(:ascii).to_sym
    rescue EncodingError
      nil
    end

    # A non-Hash container would replace (not merge into) the one the adapter builds, wiping the strict format.
    # Validated containers are copied and frozen so they can't be mutated after the check.
    def reject_nested_reserved!(params, label)
      nested = params.flat_map { |container, value| nested_reserved(params, container, value, label) }
      return if nested.empty?

      raise ConfigurationError, "#{label}: #{nested.join(', ')} can't be set through params " \
                                "(controls the strict output format or tools; use output_schema)"
    end

    # The reserved keys inside one recognized container, as "container.key". Every key must be a String or Symbol that
    # reads as UTF-8, since one that can't would reach the adapter and fail there.
    def nested_reserved(params, container, value, label)
      keys = NESTED_RESERVED_KEYS[container.downcase(:ascii)]
      return [] unless keys && !value.nil?
      raise ConfigurationError, "#{label}: #{container} must be a Hash, got #{value.class}" unless value.is_a?(Hash)

      snapshot = params[container] = value.dup.freeze
      snapshot.each_key { |key| symbolize(key, "#{label}: #{container}") }
      reserved_keys(snapshot, keys).map { |key| "#{container}.#{key.to_s.encode(Encoding::UTF_8)}" }
    end

    # Later layers override earlier ones key by key; nil removes the key (back to the provider default).
    def resolve(*layers)
      layers.compact.reduce({}) { |merged, layer| merged.merge(layer) }.compact
    end

    def normalize_thinking(thinking, label)
      return thinking if [true, false].include?(thinking)

      thinking = thinking.transform_keys(&:to_sym) if thinking.is_a?(Hash)
      unless thinking.is_a?(Hash) && thinking.any? && (thinking.keys - THINKING_KEYS).empty? && !thinking.value?(nil)
        raise ConfigurationError,
          "#{label}: thinking must be true, false, or a Hash with :effort, :budget and/or :display, " \
          "got #{thinking.inspect}"
      end

      thinking
    end
  end
end
