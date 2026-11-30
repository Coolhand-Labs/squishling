# frozen_string_literal: true

module Squishling
  class Run
    # What a Run does with a reply it rejects, or a sample's request that failed: the attempt that follows, the error it
    # raises, the reason it logs, and the token budget that can end the call before another request. A model that sends
    # back the reply it was just told was invalid, in the same chat, would do it again, so a repeated reply gives up on
    # the rest of its step's attempts.
    module Rejections
      private

      # Reports a sample's failed request. Returns its error when no attempt is left, like #record, else nil.
      def record_sample_failure(sample, error, attempt)
        stage = sample.stage
        squawk(@prompt, stage, attempt, nil, error, sample:, reask: sample.reask)
        return error if attempt == stage.size

        sample.chat = nil
        sample.retry_reason = error.message
        nil
      end

      # Ends a round whose outcomes are all recorded: raises the first sample's terminal error, or logs the retry of
      # each sample that needs one (so a call that is ending logs no retry it won't make).
      def settle(pending, errors, attempt)
        raise errors.first unless errors.empty?

        pending.reject(&:accepted).each do |sample|
          log_failure("sample #{sample.name}", attempt, sample.stage, sample.retry_reason)
        end
      end

      # The number of the attempt after attempt in path, or nil when none is left.
      def next_attempt(path, attempt, repeated)
        return (attempt + 1 if attempt < path.size) unless repeated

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
