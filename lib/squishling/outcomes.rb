# frozen_string_literal: true

module Squishling
  # What a person did with an apprentice call (Squishling.record_outcome): the answer they chose, reported against the
  # shadow request whose result they were (or weren't) shown (request_id:), or against the call as a whole (call_id:,
  # the id the app gave the call), so a comparison of the apprentice and the hardened path can say which answer
  # was right when they differ. See docs/apprentice.md.
  module Outcomes
    module_function

    # Validates the arguments and tells the resolved outer-loop agent, when it takes outcomes (responds to outcome).
    # chosen and apprentice go out as plain JSON data (see .answer), the same shape a hardened result or an LLM's goes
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

    # The answer as plain JSON data, read the way any named input is (Payload.jsonify, with no sanitizers): a class
    # that defines to_squishling is sent as what that returns, a Struct, Data (a typed result) or Set as its members,
    # and an object that isn't plain data (a model, whose every attribute a plain to_json would send) is a
    # ConfigurationError naming its class. So is a value nested too deeply, one that holds itself, one that holds a
    # file (an Image or Document, or a Pathname, IO or upload, none of which is opened: an outcome sends no file and
    # reads none), one JSON can't hold (NaN, text that isn't valid UTF-8), and one whose JSON is over
    # OuterLoopAgent::MAX_REPORTED_OUTPUT_BYTES. An error names the argument, never a value.
    def answer(value, name)
      files = []
      data = Payload.jsonify(value, "record_outcome #{name.chomp(':')}", files, read_files: false)
      raise ConfigurationError, "record_outcome #{name} can't hold a file: pass plain data" if files.any?

      too_large!(data, name)
      data
    rescue InputRejectedError => e
      raise ConfigurationError, "record_outcome #{name} can't be written as JSON: #{e.rejections.join('; ')}",
        cause: nil
    end

    def too_large!(data, name)
      max = OuterLoopAgent::MAX_REPORTED_OUTPUT_BYTES
      return if JSON.generate(data).bytesize <= max

      raise ConfigurationError, "record_outcome #{name} is over #{max} bytes as JSON: send the fields that decide " \
                                "the comparison, not the whole record"
    end

    # The person's id as a frozen UTF-8 String (see Experiment.utf8), or nil (also for a blank one). It is the app's own
    # identifier, so it is only held to what Coolhand's creator_unique_id takes: valid UTF-8 text with no control or
    # invisible characters, within CallId::MAX_LENGTH.
    def person_id(person)
      return if person.nil?

      raise ConfigurationError, person_type_message(person) unless person.is_a?(String) || person.is_a?(Integer)

      text = Experiment.utf8(private_copy(person))
      return if text && text.strip.empty?
      return text.freeze if usable_person?(text)

      raise ConfigurationError, "record_outcome person: must be valid text of at most #{CallId::MAX_LENGTH} " \
                                "characters with no control or invisible characters"
    end

    # The person's id as a String nobody else holds: the caller's String is copied once, first (String.new, so a
    # subclass's own methods never run), and everything after reads and freezes that copy, so what is checked is
    # exactly what is sent even if another thread changes the caller's String meanwhile. Experiment.utf8 returns a
    # UTF-8 copy as it is and makes a new String for any other encoding, so the result is never the caller's.
    def private_copy(person)
      person.is_a?(String) ? String.new(person) : person.to_s
    end

    def usable_person?(text)
      text && text.length <= CallId::MAX_LENGTH && !text.match?(CallId::INVISIBLE)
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
