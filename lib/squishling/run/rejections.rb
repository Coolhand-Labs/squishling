# frozen_string_literal: true

module Squishling
  class Run
    # What a Run does with a reply it rejects, or a sample's request that failed (a sample round checks every sample
    # first, then reports them): the attempt that follows, the error it raises, the reason it logs, and the token budget
    # that can end the call before another request. A model that sends back the reply it was just told was invalid, in
    # the same chat, would do it again, so a repeated reply gives up on the rest of its step's attempts, and so does a
    # rate limit, which the same model would hit again.
    module Rejections
      private

      # Checks one sample's outcome without calling a hook (so the round can tell whether it ends the call before it
      # reports any sample): runs the output check, and sets up the retry of a sample that has an attempt left (a
      # setup #settle discards when another sample's terminal outcome ends the call).
      def check(sample, (response, failure), attempt)
        stage = sample.stage
        last = attempt == stage.size
        if failure
          sample.chat = nil
          sample.retry_reason = failure.message
          # A rate limit ends a sample at once: a sample is one model, and the same model would hit it again.
          return Check.new(sample, nil, failure, false, last || failure.is_a?(RateLimitError), false)
        end

        result, errors, fenced = check_output(response, @prompt, stage[attempt - 1])
        if errors.empty?
          # A pair, since a valid result can be false or nil (a boolean or nullable schema).
          sample.accepted = [result, @client.origin_of(response)]
          return Check.new(sample, response, nil, false, false, fenced)
        end

        # A sample is one step (#samples refuses a stage that mixes them), so a repeat leaves nothing to move on to.
        repeated = sample.reask && response.content == sample.rejected.first
        invalid = invalid_output(response, errors, attempt, stage.first(attempt).map(&:model))
        unless last || repeated
          sample.rejected = [response.content, invalid.errors]
          sample.retry_reason = rejection_reason(invalid.errors, response)
        end
        Check.new(sample, response, invalid, repeated, last || repeated, fenced)
      end

      # Reports a checked sample to squawk and the outer-loop agent. A rejected or failed sample is final when it is
      # terminal, or when another sample's terminal outcome ends the call (ending): no attempt of its own will follow.
      # An accepted one is done, and final only if it was its last attempt.
      def report(checked, attempt, ending)
        sample = checked.sample
        stage = sample.stage
        error = checked.error
        final = error ? checked.terminal || ending : attempt == stage.size
        squawk(@prompt, stage, attempt, checked.response, error, sample:, reask: sample.reask,
          repeated: checked.repeated, fenced: checked.fenced, final:)
        return unless error && checked.response

        report_rejection(checked.response, error, stage, attempt, role: :sample, sample: sample.name)
      end

      # Ends a round whose samples are all checked and reported: raises the first sample's terminal error, or logs
      # the retry of each sample that needs one (so a call that is ending logs no retry it won't make).
      def settle(pending, errors, attempt)
        raise errors.first unless errors.empty?

        pending.reject(&:accepted).each do |sample|
          log_failure("sample #{sample.name}", attempt, sample.stage, sample.retry_reason)
        end
      end

      # The number of the attempt after attempt in path, or nil when none is left. skip_step: leave the rest of the
      # step's attempts out (a repeated reply, or a rate limit), so the next one is on another step.
      def next_attempt(path, attempt, skip_step)
        return (attempt + 1 if attempt < path.size) unless skip_step

        skipped = path.drop(attempt).index { |step| step != path[attempt - 1] }
        attempt + skipped + 1 if skipped
      end

      def invalid_output(response, errors, attempt, models, source = "LLM")
        InvalidOutputError.new(errors:, raw: response.content, attempts: attempt, models:, source:,
          finish_reason: response.finish_reason)
      end

      # Tells the outer-loop agent which request's reply was rejected, and why (see OuterLoopAgent::Rejection): the
      # error's messages, never the reply. Before the call retries, escalates or raises, so every rejected reply is
      # reported. path is the stage the attempt belongs to: its step names the model when the response doesn't carry
      # one. place is the role: and sample: of the attempt, as in OuterLoopAgent::Call.
      def report_rejection(response, error, path, attempt, **place)
        origin = @client.origin_of(response)
        model = origin.model || path[attempt - 1].model
        OuterLoopAgent.rejected(OuterLoopAgent::Rejection.new(label:, call_id:, request_id: origin.request_id,
          role: place[:role], sample: place[:sample], attempt:, attempts: path.size, model:,
          errors: error.error_details, apprentice: @definition.apprentice_run))
      end

      # Why an attempt was rejected, for the log: the output check's errors, plus a note when the reply was cut off.
      def rejection_reason(errors, response)
        reason = errors.join("; ")
        response.truncated? ? "#{reason} (#{InvalidOutputError::CUTOFF_NOTE})" : reason
      end

      # Raises BudgetExhaustedError when the call has spent its token budget (see Budget), before another request.
      # attempts is how many were made so far, models the ones tried, rejected the last [raw content, errors].
      def check_budget!(attempts: 0, models: nil, rejected: nil)
        exhausted = @client.exhausted_budget
        return unless exhausted

        error = BudgetExhaustedError.new(**exhausted, errors: rejected&.last || [], raw: rejected&.first,
          attempts: (attempts if attempts.positive?), models: (models.dup if models&.any?))
        log("stopped, #{error.errors.first}")
        raise error
      end
    end
  end
end
