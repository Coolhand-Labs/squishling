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
      # rescued:), or nothing outside one. rescued: is true when the champion answers after the challenger failed. An
      # apprentice's shadow run is tagged as its own arm (see Definition#apprentice_tags).
      def experiment_tags
        return apprentice_tags if apprentice_run
        return {} unless @trial

        { experiment: @trial.key, arm: @arm, fingerprint: @trial.fingerprint,
          rescued: @arm == :champion && @trial.reverted? }
      end

      # The schema the model is sent and its output checked against: the output schema, with a challenger's
      # redeclared fields in it (a Ruby result is checked against #result_schema). Its results are #schema's own type.
      def call_schema
        @schema_override ? schema&.with_overrides(@schema_override, label) : schema
      end

      # The schema a Ruby result is checked against: the challenger's redeclared fields apply to what its own
      # implementation: returns, not to the method's own implementation running on the challenger arm (which answers as
      # the champion would).
      def result_schema
        foreign = @arm == :challenger && @trial && @trial.experiment.challenger.implementation.nil?
        foreign ? schema : call_schema
      end

      # The inputs to send for the call: as given, except on the challenger arm when its arguments: transforms are
      # declared, which get a new Hash with just those argument's values replaced (instance_exec'd against the
      # receiver, given the original value and the full inputs, like a field's validate: rule) — only for an
      # argument the caller actually passed, so a transform declared for an argument this call left out doesn't add
      # it (and isn't run: it would get nil, not the value it expects). Never mutates the given inputs: a reverted
      # challenger's champion retry (see Experiment::Trial#challenge) runs on the same inputs object and must see
      # the originals, not the challenger's transformed ones.
      def resolved_inputs(inputs, receiver)
        return inputs unless @arm == :challenger && @trial

        transforms = @trial.experiment.challenger.arguments
        return inputs if transforms.empty?

        changed = transforms.each_with_object({}) do |(name, transform), result|
          result[name] = receiver.instance_exec(inputs[name], **inputs, &transform) if inputs.key?(name)
        end
        inputs.merge(changed)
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
