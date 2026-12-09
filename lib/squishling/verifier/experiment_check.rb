# frozen_string_literal: true

module Squishling
  class Verifier
    # Checks a class's experiments (see Experiment): that each names a squished method, and one that has no other
    # experiment and no apprentice mode; that its split_by, the challenger's squish: rule and implementation: method
    # take the method's inputs; that its output_schema_override redeclares fields the schema has, with their types; and
    # the challenger's settings as a call would resolve them. An experiment whose window has closed is a warning: it
    # still runs (every call gets the champion), but it is done.
    class ExperimentCheck
      def initialize(klass)
        @klass = klass
        @experiments = klass.squishling_experiments
      end

      def problems
        @experiments.flat_map { |target, experiment| experiment_problems(target, experiment) }
      end

      def warnings
        @experiments.values.select(&:ended?).map do |experiment|
          Verification::Problem.new(
            label: "#{@klass} squish_experiment #{experiment.name.inspect}",
            message: "ended at #{experiment.ends_at.getutc.iso8601}: every call gets the champion; make the winner " \
                     "the method's declaration and delete the experiment"
          )
        end
      end

      private

      def experiment_problems(target, experiment)
        where = "#{@klass} squish_experiment #{experiment.name.inspect}"
        method = target || @klass.squishling_experiment_target
        message = target_message(target, method)
        return [Verification::Problem.new(label: where, message:)] if message

        definition = @klass.squishling_definition(method)
        label = experiment.key(definition.label)
        own = method_messages(definition, experiment).map { |text| Verification::Problem.new(label:, message: text) }
        own + challenger_problems(definition, experiment)
      rescue ConfigurationError, ArgumentError => e
        [Verification::Problem.new(label: where, message: e.message)]
      end

      def target_message(target, method)
        if method.nil?
          names = @klass.squishling_methods_in_use
          return "needs on: to name its method (the class has #{names.size} squished methods: " \
                 "#{names.join(', ')})"
        end
        return "on: names #{method.inspect}, which is not a squished method" unless @klass.squished_methods.key?(method)
        return unless target.nil? && @experiments.key?(method)

        "tests #{method}, which already has an experiment; a method runs one experiment at a time"
      end

      def method_messages(definition, experiment)
        challenger = experiment.challenger
        [*apprentice_messages(definition), *split_messages(definition, experiment.split),
         *squish_messages(definition, challenger),
         *implementation_messages(definition, challenger.implementation),
         *override_messages(definition, experiment),
         *argument_messages(definition, challenger)]
      end

      def apprentice_messages(definition)
        settings = definition.apprentice
        return [] unless settings && (definition.apprentice_declared? || definition.implemented?)

        ["runs apprentice mode too; a method uses one or the other"]
      end

      def split_messages(definition, split)
        names, open = definition.input_names
        case split
        when nil then []
        when Symbol
          return [] if open || names.include?(split)

          ["split_by names #{split.inspect}, which is not an input of the method (inputs: #{names.join(', ')})"]
        else KeywordCheck.messages(split, names, open).map { |message| "split_by #{message}" }
        end
      end

      def squish_messages(definition, challenger)
        squish = challenger.squish
        # With squish: false the challenger arm runs its implementation: in place of the method's own body, so that
        # is the method that needs Ruby to run.
        runs_ruby = challenger.implementation ? ruby_body?(challenger.implementation) : definition.implemented?
        return ["challenger squish: false needs an implementation to run"] if squish == false && !runs_ruby
        return [] unless squish.is_a?(Proc)

        KeywordCheck.messages(squish, *definition.input_names).map { |message| "challenger squish: #{message}" }
      end

      def implementation_defined?(name)
        name && (@klass.method_defined?(name) || @klass.private_method_defined?(name))
      end

      # A named method with Ruby to run. A pure LLM method's wrapper has none, so it squishes; an alias of a wrapper is
      # resolved to the squished method it dispatches.
      def ruby_body?(name)
        return false unless implementation_defined?(name)

        method = @klass.instance_method(name)
        if Wrapper.wrapper_body?(method)
          return false unless implementation_defined?(method.original_name)

          method = @klass.instance_method(method.original_name)
        end
        !Wrapper.implementation(method).nil?
      end

      def implementation_messages(definition, name)
        return [] if name.nil?
        unless implementation_defined?(name)
          return ["challenger implementation: names #{name.inspect}, which the class doesn't define"]
        end

        own = Wrapper.implementation(@klass.instance_method(definition.name))&.parameters || []
        Parameters.new(@klass.instance_method(name).parameters, own).messages
          .map { |message| "challenger implementation: #{name} #{message}" }
      end

      # The arguments: keys against the method's inputs (same shape as split_by's own check), for an experiment whose
      # method wasn't known yet when it was declared (Experiment#check_argument_names checks it otherwise).
      def argument_messages(definition, challenger)
        return [] if challenger.arguments.empty?

        names, open = definition.input_names
        return [] if open

        unknown = challenger.arguments.keys - names
        return [] if unknown.empty?

        ["challenger arguments: names #{unknown.map(&:inspect).join(', ')}, which " \
         "#{unknown.one? ? 'is not an input' : 'are not inputs'} of the method (inputs: #{names.join(', ')})"]
      end

      # The redeclared fields against the method's schema: each must exist and keep its type (Schema#with_overrides).
      def override_messages(definition, experiment)
        return [] unless experiment.challenger.schema_override && definition.schema

        definition.for_challenger(nil, experiment).call_schema
        []
      rescue ConfigurationError => e
        ["challenger #{e.message.delete_prefix("#{definition.label} ")}"]
      end

      # The challenger's settings as a call resolves them (escalation, params, adapters, harness), like a rescue's.
      def challenger_problems(definition, experiment)
        derived = definition.for_challenger(nil, experiment)
        MethodCheck.new(derived, checks: MethodCheck::OVERRIDABLE,
          label: "#{experiment.key(definition.label)} challenger")
          .problems
      end

      # Whether a method (an implementation:) can be called with what the squished method is called with.
      class Parameters
        POSITIONAL = %i[req opt].freeze

        def initialize(parameters, own)
          @parameters = parameters
          @own = own
        end

        def messages
          [missing_keywords, unaccepted_keywords, positionals].compact
        end

        private

        def names(list, types) = list.filter_map { |type, name| name if types.include?(type) }

        def missing_keywords
          return if @own.any? { |type, _| type == :keyrest }

          missing = names(@parameters, %i[keyreq]) - names(@own, %i[key keyreq])
          "requires #{missing.map { |name| "#{name}:" }.join(', ')}, which the method doesn't take" if missing.any?
        end

        def unaccepted_keywords
          return if @parameters.any? { |type, _| type == :keyrest }

          unaccepted = names(@own, %i[key keyreq]) - names(@parameters, %i[key keyreq])
          return if unaccepted.empty?

          "doesn't accept #{unaccepted.map { |name| "#{name}:" }.join(', ')}, which the method takes (add **)"
        end

        def positionals
          return if @own.any? { |type, _| type == :rest }

          required = @parameters.count { |type, _| type == :req }
          given = @own.count { |type, _| POSITIONAL.include?(type) }
          "requires #{required} positional argument(s), but the method takes #{given}" if required > given
        end
      end
    end
  end
end
