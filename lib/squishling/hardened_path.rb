# frozen_string_literal: true

module Squishling
  # Holds the hardened path of a squished call to the same contract as the LLM when both paths are validated
  # (see ClassMethods#squish_validate): its return is typed and checked by the rules the LLM's output meets (the
  # fields' validate: rules, then squish_validate), and a rejected return is handed to the LLM with the draft and what
  # was wrong with it. Errors the hardened path raises are squish_rescue's.
  class HardenedPath
    def initialize(frame, definition)
      @frame = frame
      @definition = definition
    end

    # The typed result of the hardened path's return value. Under both_paths a return the schema, a field's validate:
    # rule, or squish_validate rejects is handed to the LLM: the block is yielded the reason for the log and the
    # FailureContext::Failure to tell the LLM (nil when the class sends none), and what it returns is the result.
    # Otherwise a rejected return raises. Exceptions from the developer's own squish_validate propagate as they are.
    #
    # After squish! the LLM has answered (the handed-off call is never handed off twice): its answer, returned as it
    # came, has been through every check already, and a squish_fallback's answer is the last resort, held to the schema
    # only. Anything else the method returns (the answer reshaped, or a value of its own) is its own work and is held to
    # the rules under both_paths; a rejection of it raises.
    def accept(value, &)
      typed, rejection = coerce(value)
      return reject(rejection, &) if rejection

      check_rules?(value) ? check(typed, &) : typed
    end

    # A rejected hardened return: handed off under both_paths, raised otherwise. The hand-off happens in the rescue, so
    # the rejection is the cause of whatever the LLM path raises. The Router also calls it with a parent's rejected
    # return, raised through super.
    def reject(error, &)
      raise error
    rescue InvalidOutputError
      raise unless handoff?

      hand_off(error, &)
    end

    private

    # The typed return, or the rejection the schema raised for it.
    def coerce(value)
      [@definition.coerce(value), nil]
    rescue InvalidOutputError => e
      [nil, e]
    end

    # The field rules and squish_validate on the typed result, against the schema the hardened result was typed by.
    def check(typed, &)
      checker = OutputCheck.new(@definition, @frame.receiver, @frame.inputs)
      problems = checker.rule_errors(typed, @definition.result_schema)
      return typed if problems.empty?

      details = InvalidOutputError::Detail.from(problems, :validator)
      reject(InvalidOutputError.new(errors: details, raw: typed, source: "Deterministic"), &)
    end

    # Whether the field rules and squish_validate judge this return: both_paths is on and there is a typed result, and
    # it is not the answer squish! gave back untouched (the LLM's own, already judged). After a squish_fallback's answer
    # nothing is judged, the method's own return included: the fallback was the last resort. A squish! that raised left
    # no answer, so what the method returns then is its own work and is judged.
    def check_rules?(value)
      return false unless both_paths? && @definition.schema

      return true unless @frame.handed_off

      answer = @frame.answer
      answer.nil? || !(answer.fallback || value.equal?(answer.value))
    end

    def handoff?
      both_paths? && !@frame.handed_off && llm_capable?
    end

    # Whether both paths are validated: the class's `squish_validate both_paths:`, else the configured default.
    def both_paths?
      [@definition.klass.squishling_both_paths, Squishling.config.validate_both_paths].find { |on| !on.nil? }
    end

    # A hand-off needs something to say and a shape to answer in. Without a purpose a rejected return raises; without
    # a schema there is no typed return, so squish_validate doesn't run (see #accept).
    def llm_capable?
      @definition.purpose_declared? && !@definition.schema.nil?
    end

    # Hands the call to the LLM with what was wrong (see FailureContext), unless the class sends none.
    def hand_off(error)
      reason = "hardened output rejected"
      Squishling.config.logger&.warn("[Squishling] #{@definition.label} #{reason}, handing off to the LLM")
      yield reason, FailureContext.rejected(@definition.klass, error)
    end
  end
end
