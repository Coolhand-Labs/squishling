# frozen_string_literal: true

module Squishling
  module OuterLoopAgents
    # What the Coolhand outer-loop agent sends Coolhand.experiment_service about an experiment (see Experiment and
    # docs/coolhand.md#experiments): its registration, each exposure, and the end of its window. Plain JSON data, times
    # in ISO 8601 UTC; never a call's inputs or output, or a unit's value.
    module ExperimentPayloads
      module_function

      def registration(exposure)
        signals = exposure.hypothesis.to_h.except(:text).transform_values { |names| names.map(&:to_s) }
        {
          type: "experiment.registered", experiment_key: exposure.experiment, name: exposure.name.to_s,
          workload: exposure.label, fingerprint: exposure.fingerprint,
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

      def ending(ending)
        { type: "experiment.ended", experiment_key: ending.experiment, fingerprint: ending.fingerprint,
          ended_at: iso(ending.ends_at), noticed_at: iso(ending.noticed_at) }
      end

      def iso(time) = time&.getutc&.iso8601(3)
    end
  end
end
