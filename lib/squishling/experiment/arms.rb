# frozen_string_literal: true

module Squishling
  class Experiment
    # What a Definition knows about the experiment a call is part of: which arm it answers on, the trial it belongs to,
    # and the fields a challenger redeclares. Included in Definition.
    module Arms
      # The call's Experiment::Trial and the arm this definition answers on (:champion or :challenger), set on the
      # definitions of a call under an experiment (see #for_champion, #for_challenger), nil otherwise.
      attr_reader :trial, :arm

      # This definition as the challenger of an experiment's call (see Experiment::Trial): the challenger's settings
      # layered on top like a squish! call's, and its redeclared fields in the schema it sends and checks. trial is nil
      # when the settings are only being checked.
      def for_challenger(trial, experiment)
        challenger = experiment.challenger
        overlay("challenger", challenger.definition_settings, handed_off: @handed_off)
          .experiment!(trial, :challenger, challenger.schema_override)
      end

      # This definition as the champion of an experiment's call: the same settings, its requests tagged.
      def for_champion(trial)
        dup.experiment!(trial, :champion, nil)
      end

      # What squawk metadata says about the experiment the call is part of (an outer-loop agent's Call gets all but
      # rescued:), or nothing outside one. rescued: is true when the champion answers after the challenger failed.
      def experiment_tags
        return {} unless @trial

        { experiment: @trial.key, arm: @arm, fingerprint: @trial.fingerprint,
          rescued: @arm == :champion && @trial.reverted? }
      end

      # The schema a call sends the model and checks what comes back against (from either path): the output schema,
      # with a challenger's redeclared fields in it. Its results are #schema's own type either way.
      def call_schema
        @schema_override ? schema&.with_overrides(@schema_override, label) : schema
      end

      protected

      # Puts this definition in an experiment's call (see Experiment::Trial). Returns self.
      def experiment!(trial, arm, schema_override)
        @trial = trial
        @arm = arm
        @schema_override = schema_override
        self
      end
    end
  end
end
