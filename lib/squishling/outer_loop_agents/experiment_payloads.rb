# frozen_string_literal: true

module Squishling
  module OuterLoopAgents
    # What the Coolhand outer-loop agent sends Coolhand.experiment_service about an experiment (see Experiment and
    # docs/coolhand.md#experiments): its registration, each exposure, and the end of its window. Plain JSON data, times
    # in ISO 8601 UTC; never a call's inputs, the model's output, or a unit's value. An apprentice's shadow exposure
    # carries the hardened result, unless withheld (see shadow_exposure). A registration carries the declared goal, when
    # there is one, at the top level; it isn't part of the fingerprint, so a later registration restates it.
    module ExperimentPayloads
      module_function

      def registration(exposure)
        signals = exposure.hypothesis.to_h.except(:text).transform_values { |names| names.map(&:to_s) }
        {
          type: "experiment.registered", experiment_key: exposure.experiment, name: exposure.name.to_s,
          workload: exposure.label, fingerprint: exposure.fingerprint, **goal(exposure.goal),
          hypothesis: { text: exposure.hypothesis.text, **signals },
          window: { starts_at: iso(exposure.starts_at), ends_at: iso(exposure.ends_at) }, unit: exposure.unit,
          traffic_percent: exposure.traffic_percent, challenger: exposure.challenger,
          squawk_on_end: exposure.squawk_on_end, squishling_version: VERSION, sent_at: iso(Time.now)
        }
      end

      # messages: false leaves out a revert's error message (config.coolhand_rejection_feedback).
      def exposure(exposure, messages: true)
        facts = exposure.facts.to_h
        facts[:error_message] = nil unless messages
        {
          type: "experiment.exposure", experiment_key: exposure.experiment, fingerprint: exposure.fingerprint,
          arm: exposure.arm.to_s, unit_bucket: exposure.unit_bucket, traffic_percent: exposure.traffic_percent,
          call_id: exposure.call_id, request_ids: exposure.request_ids,
          accepted_request_id: exposure.accepted_request_id, occurred_at: iso(exposure.occurred_at),
          facts:
        }
      end

      # The most of an apprentice's hardened result an exposure carries, serialized; a larger one is left out (and the
      # exposure says so with baseline_output_truncated: true), since a partial result would mislead.
      MAX_BASELINE_OUTPUT_BYTES = OuterLoopAgent::MAX_REPORTED_OUTPUT_BYTES

      # A shadow test's registration (see Apprentice::Review): the apprentice on its own key, beside a code baseline
      # (the method's hardened path, which serves every call). It has no hypothesis, window end, or traffic share.
      def shadow_registration(review)
        {
          type: "experiment.registered", traffic_mode: "shadow", experiment_key: review.experiment,
          name: Apprentice::ARM.to_s, workload: review.label, fingerprint: review.fingerprint, **goal(review.goal),
          baseline: { type: "code", label: review.label },
          challenger: { changed: review.settings.keys, settings: review.settings },
          window: { starts_at: iso(review.occurred_at) }, squishling_version: VERSION, sent_at: iso(Time.now)
        }
      end

      # One shadow run as a paired exposure: both arms ran, the baseline served. outcome is left out without a key:,
      # and tokens when the run made no request. A run that ended before it had a call id (when: or building the
      # request raised) gets a fresh one, since Coolhand dedupes on it. baseline_output is the hardened result (unless
      # report_baseline_output: false withheld it), top-level, as Coolhand caps facts.
      def shadow_exposure(review)
        {
          type: "experiment.exposure", experiment_key: review.experiment, fingerprint: review.fingerprint,
          arm: Apprentice::ARM.to_s, unit_bucket: nil, traffic_percent: nil,
          call_id: review.call_id || SecureRandom.uuid, request_ids: review.request_ids,
          accepted_request_id: review.request_id,
          occurred_at: iso(review.occurred_at), facts: shadow_facts(review), **baseline_output(review)
        }
      end

      def shadow_facts(review)
        facts = { match: review.match, outcome: review.outcome&.to_s, latency_ms: review.latency_ms,
                  baseline_latency_ms: review.baseline_latency_ms, error: review.error&.name, tokens: review.tokens,
                  attempts: review.request_ids.size }
        facts.delete(:outcome) unless review.outcome
        facts.delete(:tokens) unless review.tokens
        facts
      end

      # A mismatch's feedback revised_output (the hardened result as JSON) and whether it was left out for being over
      # MAX_BASELINE_OUTPUT_BYTES, as baseline_output is: [json, false], [nil, true], or [nil, false] for a match or
      # when report_baseline_output: false withheld it.
      def revision(review)
        return [nil, false] if review.match || !review.report_baseline_output

        json = JSON.generate(review.ruby)
        json.bytesize > MAX_BASELINE_OUTPUT_BYTES ? [nil, true] : [json, false]
      end

      def baseline_output(review)
        return {} unless review.report_baseline_output
        return { baseline_output_truncated: true } if JSON.generate(review.ruby).bytesize > MAX_BASELINE_OUTPUT_BYTES

        { baseline_output: review.ruby }
      end

      # The goal as a registration's field: left out when none was declared.
      def goal(goal) = goal ? { goal: } : {}

      def ending(ending)
        { type: "experiment.ended", experiment_key: ending.experiment, fingerprint: ending.fingerprint,
          ended_at: iso(ending.ends_at), noticed_at: iso(ending.noticed_at) }
      end

      def iso(time) = time&.getutc&.iso8601(3)
    end
  end
end
