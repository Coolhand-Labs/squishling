# frozen_string_literal: true

module Squishling
  class Run
    # What a Run tells the squawk hook (see Squawk) and an outer-loop agent that defines report (see
    # OuterLoopAgent.reporter): the report of each attempt, and the one final report of a call that a token budget or a
    # disagreement stopped. Both get the same report, under the same squawk_on: gate.
    module Reports
      # Set on a stop error once it has been reported (see #report_stop).
      REPORTED = :@squawk_reported
      private_constant :REPORTED

      # Reports to squawk the BudgetExhaustedError or DisagreementError that stopped the call: one final report with
      # the error, for an ending that no attempt of its own reported (the attempt before a budget stop was already
      # reported, as not final, and a disagreement's samples were both accepted). Nothing was sent, so there is no
      # output, and the provider and params are unknown (the stop comes from the harness, not from a step).
      # Internal: Invoker calls it once, whatever the harness, so a custom harness has nothing to do.
      def report_stop(error)
        attempts = error.attempts.to_i
        return if error.instance_variable_get(REPORTED)
        return unless Squawk.report?(@definition.squawk_on, attempts, error, true)

        sinks = report_sinks
        return if sinks.empty?

        # Marked first, so an error that comes back through an outer squished call (or a second report_stop) is not
        # reported again, and a hook that raises doesn't get the same error again either.
        error.instance_variable_set(REPORTED, true)
        metadata = squawk_metadata(
          attempt: attempts, attempts:, final: true, model: error.models&.last, input: @prompt.input,
          stopped: error.is_a?(BudgetExhaustedError) ? :budget : :disagreement
        )
        deliver(sinks, output: nil, metadata:, error:)
      end

      private

      # Where a report goes: the squawk hook, then the outer-loop agent's report when it defines one and squawk isn't
      # silenced for this method. Both are callables taking the report's keywords.
      def report_sinks
        [@definition.squawk, (OuterLoopAgent.reporter unless @definition.squawk_silenced?)].compact
      end

      def deliver(sinks, **report)
        sinks.each { |sink| Squawk.call(sink, **report) }
      end

      # Runs the observability hook, if any, with this attempt's raw output (nil when the call itself failed),
      # the error that ended it (nil when it was accepted), and what was asked. role is nil for escalation
      # attempts, :sample (with the sample's name) or :judge. reask is whether the attempt retried in the same chat,
      # repeated whether it sent back the reply the attempt before it was rejected for, and final whether no attempt
      # follows it.
      def squawk(prompt, path, attempt, response, error, sample: nil, reask: false, repeated: false,
        final: attempt == path.size)
        return unless Squawk.report?(@definition.squawk_on, attempt, error, final)

        sinks = report_sinks
        return if sinks.empty?

        step = path[attempt - 1]
        metadata = squawk_metadata(
          attempt:, attempts: path.size, final:, repeated:, model: response&.model || step.model,
          provider: step.provider, params: step.request_params(reask), input: prompt.input, response:,
          role: sample ? :sample : prompt.role, sample: sample&.name
        )
        deliver(sinks, output: response&.content, metadata:, error:)
      end

      def squawk_metadata(attempt:, attempts:, final:, model:, input:, repeated: false, provider: nil, params: nil,
        response: nil, role: nil, sample: nil, stopped: nil)
        {
          label:, attempt:, attempts:, final:, repeated:, model:, provider:, params:, input:,
          usage: response&.usage, finish_reason: response&.finish_reason, role:, sample:, stopped:,
          call_id:, apprentice: @definition.apprentice_run
        }
      end
    end
  end
end
