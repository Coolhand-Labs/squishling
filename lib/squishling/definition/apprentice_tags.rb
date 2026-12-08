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
        dup.tap do |copy|
          copy.instance_variable_set(:@apprentice_run, true)
          copy.instance_variable_set(:@apprentice_tags, copy.apprentice_tags)
        end
      end

      # What an apprentice's requests are tagged with, like an experiment's (see Experiment::Arms#experiment_tags): its
      # key ("Class#method:apprentice"), the :apprentice arm, and its fingerprint (see #apprentice_fingerprint).
      def apprentice_tags
        @apprentice_tags || { experiment: Apprentice.experiment_key(label), arm: Apprentice::ARM,
                              fingerprint: apprentice_fingerprint, rescued: false }.freeze
      end

      # What an apprentice's shadow run sends its requests with, as plain data (see Experiment.plain): the model, or the
      # escalation when there is more to it than one attempt on one model (nothing for the adapter's default model), and
      # the provider, the harness (when it isn't the default), and the generation params (when there are any).
      def apprentice_settings
        path, provider = declared_path
        settings = { provider:, harness: (harness.type unless harness.equal?(Harness::DEFAULT)),
                     params: (params unless params.empty?) }
        Experiment.plain({ **path_settings(path), **settings }.compact)
      end

      private

      # What the shadow run sends, digested as an experiment's challenger is (Experiment.fingerprint), so it changes
      # when the apprentice's configuration does: #apprentice_settings, the whole escalation, the harness's options,
      # and the declared purpose and append_to_purpose (a Proc by where it is defined).
      def apprentice_fingerprint
        appended = klass.squishling_append_to_purpose + (@append_to_purpose || [])
        Experiment.fingerprint({ settings: apprentice_settings, escalation: declared_path.first,
                                 harness: harness.options, purpose: declared_purpose, append_to_purpose: appended })
      end

      # An escalation path as #apprentice_settings shows it.
      def path_settings(path)
        return {} if path.equal?(DEFAULT_STEP_PATH)

        step = path.first
        bare = path.one? && step == ModelPath.normalize_step(step[:model], label)
        bare ? { model: step[:model] } : { escalation: path.map(&:compact) }
      end
    end
  end
end
