# frozen_string_literal: true

module Squishling
  class Definition
    # How overrides go on top of a declared definition: a squish! call's (see Definition#for_call) and an experiment
    # challenger's (see Experiment::Arms#for_challenger), checked and layered the same way. Included in Definition.
    module Layering
      private

      # This definition with overrides layered on top, as a squish! call does (see #for_call). what names the overrides
      # in errors ("squish!", "challenger"). It stays in the call's experiment, on the same arm.
      def overlay(what, overrides, handed_off:, context: nil)
        self.class.new(
          klass:, name:, output_schema: @output_schema, guards: @guards, fallback: @fallback,
          validator: @validator, sanitizer: @sanitizer, squawk: @squawk, squawk_on: @squawk_on, call_id: @call_id,
          call_context: @call_context.merge((context || {}).transform_keys(&:to_sym)), handed_off:,
          **layered(normalized(what, overrides))
        ).experiment!(@trial, @arm, @schema_override)
      end

      # The overrides, checked and normalized as a squish! call's are. Raises ConfigurationError for a bad one.
      def normalized(what, overrides)
        where = "#{label} #{what}"
        path = ModelPath.declare(overrides[:model], overrides[:escalation], where)
        if overrides[:provider] && !path
          raise ConfigurationError, "#{label}: #{what} provider: needs a model: or escalation:"
        end

        appended = overrides[:append_to_purpose]
        { path:, provider: overrides[:provider], purpose: overrides[:purpose],
          appended: appended.nil? ? [] : Appendices.normalize(appended, where),
          params: overrides[:params] && Params.normalize(overrides[:params], "#{where} params"),
          cache: Cache.normalize(overrides[:cache], "#{where} cache"),
          harness: overrides[:harness].nil? ? nil : Harness.normalize(overrides[:harness], where),
          failure_context: checked_failure_context(overrides, where),
          budget: Budget.build(where, output: overrides[:max_total_output_tokens],
            input: overrides[:max_total_input_tokens]) }
      end

      # failure_context: as true or false (a challenger's, see Experiment; a nil it is given is refused), or nil when
      # it isn't given.
      def checked_failure_context(overrides, where)
        return unless overrides.key?(:failure_context)

        Configuration.boolean!("#{where} failure_context:", overrides[:failure_context])
      end

      # This definition's settings with the normalized overrides on top.
      def layered(overrides)
        path = overrides[:path]
        {
          purpose: overrides[:purpose] || @purpose, append_to_purpose: [*@append_to_purpose, *overrides[:appended]],
          model: path || @model, provider: path ? overrides[:provider] : @provider,
          # merge, not Params.resolve: a nil at the method level must still unset the class's key.
          params: overrides[:params] ? (@params || {}).merge(overrides[:params]) : @params,
          cache: overrides[:cache].nil? ? @cache : overrides[:cache],
          harness: overrides[:harness] || @harness, budget: @budget.merge(overrides[:budget]),
          failure_context: overrides[:failure_context].nil? ? @failure_context : overrides[:failure_context]
        }
      end
    end
  end
end
