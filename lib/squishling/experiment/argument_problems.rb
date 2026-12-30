# frozen_string_literal: true

module Squishling
  class Experiment
    # What a challenger's arguments: are checked against: the method it tests (see Experiment.argument_problems).
    # Included into Experiment's singleton class.
    module ArgumentProblems
      # Each problem with a challenger's arguments: against the method it tests: a key naming an argument the method
      # doesn't have, or a transform whose shape doesn't accept the value and the inputs (like a field's validate:
      # rule). Shared by the eager check (Experiment#check_arguments, when the method's inputs are already known)
      # and the deferred one (Verifier::ExperimentCheck#argument_messages, otherwise). The name check is skipped
      # when the method takes ** (open): it could be anything. The shape check always runs: a transform's own
      # callable shape is checked independent of which names exist, since open or not it is still called with the
      # method's actual inputs.
      def argument_problems(definition, arguments)
        return [] if arguments.empty?

        names, open = definition.input_names
        name_messages = open ? [] : unknown_argument_messages(arguments.keys, names)
        name_messages + argument_shape_messages(arguments, names, open)
      end

      private

      def unknown_argument_messages(keys, names)
        unknown = keys - names
        return [] if unknown.empty?

        ["challenger arguments: names #{unknown.map(&:inspect).join(', ')}, which " \
         "#{unknown.one? ? 'is not an input' : 'are not inputs'} of the method (inputs: #{names.join(', ')})"]
      end

      def argument_shape_messages(arguments, names, open)
        arguments.flat_map do |name, transform|
          Verifier::KeywordCheck.value_messages(transform, names, open, noun: "argument's value")
            .map { |message| "challenger arguments: #{name.inspect} #{message}" }
        end
      end
    end
  end
end
