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

      # What the apprentice sends its requests with, as plain data (see Experiment.plain), for an outer-loop agent to
      # describe it: the model, or the escalation when there is more to it than one attempt on one model (nothing for
      # the adapter's default model), and the provider, the harness (when it isn't the default), and the generation
      # params (when there are any).
      def apprentice_settings
        path, provider = declared_path
        settings = { provider:, harness: (harness.type unless harness.equal?(Harness::DEFAULT)),
                     params: (params unless params.empty?) }
        Experiment.plain({ **path_settings(path), **settings }.compact)
      end

      private

      # An escalation path as #apprentice_settings shows it.
      def path_settings(path)
        return {} if path.equal?(DEFAULT_PATH)

        step = path.first
        bare = path.one? && step == ModelPath.normalize_step(step[:model], label)
        bare ? { model: step[:model] } : { escalation: path.map(&:compact) }
      end

      def build_apprentice_tags
        { experiment: Apprentice.experiment_key(label), arm: Apprentice::ARM, fingerprint: apprentice_fingerprint,
          rescued: false }.freeze
      end

      # What the shadow run sends and how its output is checked, as declared, digested as an experiment's challenger is
      # (Experiment.fingerprint), so it changes when the apprentice's configuration does: the escalation (or model),
      # provider, harness and its options, params, prompt caching, token budget, the declared purpose and
      # append_to_purpose (a section's source), the squish_context names and sanitizers, the output schema, its fields'
      # validate: rules, and squish_validate, and code_fence: when on (left out when off, so a fingerprint changes only
      # when the feature is turned on). A Proc counts by where it is defined.
      def apprentice_fingerprint
        path, provider = declared_path
        appended = append_to_purpose.map { |item| item.is_a?(Proc) ? item : Appendices.render_item(item) }
        settings = { escalation: path, provider:, harness: harness.type, harness_options: harness.options,
                     params:, cache:, budget:, purpose: declared_purpose, append_to_purpose: appended,
                     context: context_names, sanitizers:, schema: schema&.json_schema,
                     field_validators: schema&.field_validators, validator: }
        settings[:code_fence] = true if code_fence
        Experiment.fingerprint(settings)
      end
    end
  end
end
