# frozen_string_literal: true

module Squishling
  class Definition
    # The definition of an apprentice's shadow run (see Apprentice), and the experiment tags its requests carry.
    # Included in Definition.
    module ApprenticeTags
      # This definition for an apprentice's shadow run of a call: the same settings, its requests marked as the
      # apprentice's (see OuterLoopAgent::Call#apprentice) and tagged with its experiment key, arm, and fingerprint (see
      # #apprentice_tags).
      def for_apprentice
        dup.tap { |copy| copy.instance_variable_set(:@apprentice_run, true) }
      end

      # What an apprentice's requests are tagged with, like an experiment's (see Experiment::Arms#experiment_tags): its
      # key ("Class#method:apprentice"), the :apprentice arm, and its fingerprint (see #apprentice_fingerprint). First
      # read inside the shadow run, so a call when: skips never pays for the digest, and an error building it is the
      # shadow run's; kept for the rest of that run.
      def apprentice_tags
        return @apprentice_tags ||= build_apprentice_tags if apprentice_run

        build_apprentice_tags
      end

      private

      def build_apprentice_tags
        { experiment: Apprentice.experiment_key(label), arm: Apprentice::ARM, fingerprint: apprentice_fingerprint,
          rescued: false }.freeze
      end

      # What the shadow run sends and how its output is checked, as declared, digested as an experiment's challenger is
      # (Experiment.fingerprint), so it changes when the apprentice's configuration does: the escalation (or model),
      # provider, harness and its options, params, prompt caching, token budget, the declared purpose and
      # append_to_purpose (a section's source), the squish_context names and sanitizers, the output schema, its fields'
      # validate: rules, and squish_validate. A Proc counts by where it is defined.
      def apprentice_fingerprint
        path, provider = declared_path
        appended = append_to_purpose.map { |item| item.is_a?(Proc) ? item : Appendices.render_item(item) }
        Experiment.fingerprint({ escalation: path, provider:, harness: harness.type, harness_options: harness.options,
                                 params:, cache:, budget:, purpose: declared_purpose, append_to_purpose: appended,
                                 context: context_names, sanitizers:, schema: schema&.json_schema,
                                 field_validators: schema&.field_validators, validator: })
      end
    end
  end
end
