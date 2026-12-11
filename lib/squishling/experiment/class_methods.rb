# frozen_string_literal: true

module Squishling
  class Experiment
    # The class-level DSL of experiments (squish_experiment), and how a class finds the experiment a method runs.
    # Included in Squishling::ClassMethods.
    module ClassMethods
      # Tests one change to a squished method on live traffic: the method as declared (the champion) against one
      # challenger, each call served by one of them, until the window's end (see Experiment and docs/experiments.md).
      # on: names the method; it may be left out when the class has one squished method. A method runs one experiment
      # at a time. goal: says, in prose, what decision the test informs and what a mistake costs; it is sent to the
      # outer-loop agent with the experiment, and is not part of its fingerprint (see Experiment.normalize_goal).
      #   squish_experiment :haiku_is_enough, goal: "Move triage to Haiku if it misroutes no more tickets" do
      #     hypothesis "Haiku triages as well as Sonnet, for less", lowers: :cost, holds: [:feedback, :failures]
      #     window starts_at: "2026-12-01", ends_at: "2026-12-21"
      #     split_by :account_id
      #     challenger traffic_percent: 20, model: "claude-haiku-4-5"
      #   end
      def squish_experiment(name, on: nil, goal: nil, &)
        experiment = Experiment.declare(self, name, on, goal:, &)
        experiments = (@squishling_experiments ||= {})
        if experiments.key?(experiment.target)
          raise ConfigurationError, "#{self} squish_experiment #{name.inspect}: " \
                                    "#{experiment.target || 'the method'} already has an experiment; a method runs " \
                                    "one experiment at a time"
        end

        experiments[experiment.target] = experiment
        self
      end

      # The experiments declared on this class and its ancestors, by the method they name (nil when on: was left out),
      # a subclass's over its parent's.
      def squishling_experiments
        squishling_inherited(:squishling_experiments, {}).merge(@squishling_experiments || {})
      end

      # The experiment a squished method runs, or nil.
      def squishling_experiment(name)
        experiments = squishling_experiments
        return if experiments.empty?

        experiments[name.to_sym] || (experiments[nil] if squishling_experiment_target == name.to_sym)
      end

      # The method an experiment declared without on: tests: the class's one squished method in use, or nil when it has
      # none or more than one.
      def squishling_experiment_target
        names = squishling_methods_in_use
        names.first if names.size == 1
      end

      # The squished methods the class uses: every one but the default method (call, squished in every class) when it
      # has no implementation and no output schema.
      def squishling_methods_in_use
        squished_methods.keys.reject do |name|
          definition = squishling_definition(name)
          name == Squishling::ClassMethods::DEFAULT_METHOD && !definition.implemented? && definition.schema.nil?
        rescue ConfigurationError, ArgumentError
          false
        end
      end
    end
  end
end
