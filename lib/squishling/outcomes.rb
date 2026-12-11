# frozen_string_literal: true

module Squishling
  # What a person did with an apprentice call (Squishling.record_outcome): the answer they chose, reported against the
  # shadow request whose result they were (or weren't) shown (request_id:), or against the call as a whole (call_id:,
  # the id the app gave the call), so a comparison of the apprentice and the Ruby can say which answer was right when
  # they differ. See docs/apprentice.md.
  module Outcomes
    module_function

    # Validates the arguments and tells the resolved outer-loop agent, when it takes outcomes (responds to outcome).
    # chosen and apprentice go out as plain JSON data (see Schema.plain), the same shape a Ruby result or an LLM's goes
    # through, so they compare with both. Returns nil.
    def record(chosen:, request_id: nil, call_id: nil, apprentice: nil, person: nil)
      request_id, call_id = target(request_id, call_id)
      raise ConfigurationError, no_chosen if chosen.nil?

      OuterLoopAgent.outcome(OuterLoopAgent::Outcome.new(request_id:, call_id:, chosen: answer(chosen, "chosen:"),
        apprentice: apprentice.nil? ? nil : answer(apprentice, "apprentice:"), person: person_id(person)))
      nil
    end

    # [request_id, call_id] with exactly one of them given and valid, the other nil: the shadow request an apprentice's
    # report named, or the id the app gave the call (see Squishling.with_call_id). Naming both would leave it unclear
    # which one the outcome is about.
    def target(request_id, call_id)
      if request_id.nil? == call_id.nil?
        raise ConfigurationError, "record_outcome needs exactly one of request_id: (the apprentice report's " \
                                  "metadata[:request_id]) or call_id: (the id you gave the call)"
      end
      return [CallId.validate_request_id(request_id, "record_outcome request_id:"), nil] unless request_id.nil?

      [nil, CallId.validate(call_id, "record_outcome call_id:")]
    end

    # The answer as plain JSON data. Data JSON can't hold (NaN, text that isn't valid UTF-8) is a ConfigurationError
    # that names the argument, never its value. The value is serialized with to_json like any result: pass plain data
    # (a result, or a Hash of the output's fields), not a model.
    def answer(value, name)
      Schema.plain(value)
    rescue JSON::JSONError, EncodingError
      raise ConfigurationError, "record_outcome #{name} can't be written as JSON (NaN, or text that isn't valid UTF-8)"
    end

    # The person's id as a String, or nil (also for a blank one). It is the app's own identifier, so it is only held to
    # what Coolhand's creator_unique_id takes: valid UTF-8 text with no control or invisible characters, within
    # CallId::MAX_LENGTH.
    def person_id(person)
      return if person.nil? || blank_person?(person)

      raise ConfigurationError, person_type_message(person) unless person.is_a?(String) || person.is_a?(Integer)

      text = person.to_s
      return text.dup.freeze if usable_person?(text)

      raise ConfigurationError, "record_outcome person: must be valid text of at most #{CallId::MAX_LENGTH} " \
                                "characters with no control or invisible characters"
    end

    # A String is only read for blankness when it is valid text, which String#strip needs.
    def blank_person?(person) = person.is_a?(String) && person.valid_encoding? && person.strip.empty?

    def usable_person?(text)
      text.valid_encoding? && text.length <= CallId::MAX_LENGTH && !text.match?(CallId::INVISIBLE)
    end

    def person_type_message(person)
      "record_outcome person: must be a String or Integer, got #{Appendices.describe(person)}"
    end

    def no_chosen
      "record_outcome chosen: is the answer the person chose, as a result or a Hash of the method's output fields " \
        "(nil fields for \"none of them\"), not nil"
    end
  end
end
