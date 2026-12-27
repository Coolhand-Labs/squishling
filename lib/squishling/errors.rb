# frozen_string_literal: true

module Squishling
  class Error < StandardError; end

  # A programming or setup mistake (missing purpose/schema, non-strict schema, unknown model,
  # missing API key). Never retried and never passed to squish_fallback.
  class ConfigurationError < Error; end

  # The provider answered a request with HTTP 400 (or another 4xx that isn't a credentials, billing, model, redirect,
  # or too-long-input problem; the adapter decides which, see Adapter::Base#http_failure). Still a ConfigurationError:
  # never retried, escalated, or passed to a fallback. The provider's message is never repeated; the machine-readable
  # status and code its error body carries are, when they are plain tokens (e.g. "INVALID_ARGUMENT",
  # "invalid_request_error"). Both are nil when the body has none.
  class RequestRejectedError < ConfigurationError
    attr_reader :provider_status, :provider_code

    def initialize(message, provider_status: nil, provider_code: nil)
      @provider_status = provider_status
      @provider_code = provider_code
      super(message)
    end
  end

  # Squishling.verify! found problems in the squished classes' setup. report holds them all (see Verification::Report).
  class VerificationError < ConfigurationError
    attr_reader :report

    def initialize(report)
      @report = report
      super(report.to_s)
    end

    def problems
      report.problems
    end
  end

  # An input the call would send was refused before any request was made: the sanitizer (squish_sanitize) rejected it
  # (reject.call), the files are over max_files, max_file_bytes, or max_total_file_bytes, a file is empty or
  # unreadable, or its type isn't one an adapter can send (a fax's TIFF nobody converted). Never retried or
  # escalated, and not passed to squish_fallback: the
  # input is what's wrong, so the caller decides what to do about it. rejections holds every problem found, each with
  # the path of the input in the call ("arguments.pages[1]", nil when it isn't one input's), never the value, the
  # bytes, a file name, or a URL (a rejection message you wrote with reject.call is your own: don't put values in it).
  class InputRejectedError < Error
    Rejection = Data.define(:path, :message) do
      def to_s = path ? "#{path}: #{message}" : message
    end

    attr_reader :rejections

    def initialize(rejections, label: nil)
      @rejections = rejections.freeze
      super("#{"#{label}: " if label}#{@rejections.join('; ')}")
    end

    def self.single(message, label: nil, path: nil)
      new([Rejection.new(path, message)], label:)
    end
  end

  # Output that didn't match the schema (or a squish_validate check): from the LLM after every attempt in the
  # escalation, or from a hardened-path or fallback return.
  class InvalidOutputError < Error
    # Added to the message (and the log line) when the last reply was cut off at the output token cap.
    CUTOFF_NOTE = "cut off at the output token limit"

    # One entry of #error_details: the message and where it came from.
    #   :schema      a JSON Schema error; it can name a key the model chose (a disallowed additional property), as a
    #                JSON pointer kept to one line and POINTER_LIMIT characters (see Schema#validate)
    #   :validator   your own squish_validate or field validate: message, verbatim (so it holds model values only if you
    #                interpolate them)
    #   :parse       a message about a response or return value that didn't parse (not valid JSON, empty,
    #                a value JSON can't represent)
    #   :squishling  any other text Squishling or a custom harness wrote
    Detail = Data.define(:message, :source) do
      # One detail per message, all from the same source.
      def self.from(messages, source) = messages.map { |message| new(message, source) }

      def initialize(message:, source:)
        unless Detail::SOURCES.include?(source)
          raise ArgumentError, "unknown error source #{source.inspect} (expected #{Detail::SOURCES.join(', ')})"
        end

        # Frozen: the same String goes to the outer-loop agent, the re-ask message, and InvalidOutputError#errors.
        super(message: -message.to_s, source:)
      end

      # Whether the message can contain text the model chose, so a sink with its own control syntax should escape
      # it. Your own squish_validate messages are never flagged, even if you interpolate result values into them.
      def model_derived? = source == :schema
    end
    Detail::SOURCES = %i[schema validator parse squishling].freeze

    # models: the model ids tried, one per attempt (nil entries mean the adapter's default model; a budget stop in
    # Run#samples lists each round's distinct models instead). finish_reason: why the provider stopped on the last
    # attempt (a Symbol such as :stop or :max_tokens; nil when unknown or not from an LLM).
    # errors: Strings, or Details; a String counts as :squishling text.
    attr_reader :errors, :error_details, :raw, :attempts, :models, :finish_reason

    def initialize(errors:, raw: nil, source: "LLM", attempts: nil, models: nil, finish_reason: nil)
      @error_details = errors.map { |error| error.is_a?(Detail) ? error : Detail.new(error.to_s, :squishling) }
      @error_details.freeze
      @errors = @error_details.map(&:message).freeze
      @raw = raw
      @attempts = attempts
      @models = models
      @finish_reason = finish_reason
      tries = attempts ? " after #{attempts} attempt#{'s' unless attempts == 1}" : ""
      cutoff = " (#{CUTOFF_NOTE})" if truncated?
      super("#{source} output was invalid#{tries}: #{@errors.join('; ')}#{cutoff}")
    end

    # Whether the last reply was cut off at the output token cap, so raising max_output_tokens (leaving room for any
    # thinking budget) is the fix rather than changing the prompt or validator.
    def truncated?
      finish_reason == :max_tokens
    end
  end

  # A harness's samples (the squishsum harnesses', or a custom one's) were valid but didn't agree, and either no
  # judge was declared (verdict nil) or the judge rejected both (verdict :neither, with its reason). candidates
  # holds the typed results (or bare JSON values for non-object schemas), so a squish_fallback can still return one
  # of them, and raw holds them as plain data: to_h (symbol keys) for a typed result, the bare value otherwise. Unlike
  # the candidates a judge is sent (Schema.plain), raw is not JSON round-tripped, so its keys stay symbols.
  # models names the model behind each role (sample a, sample b, then the judge if one ran), not one entry per
  # attempt; attempts is nil.
  class DisagreementError < InvalidOutputError
    attr_reader :candidates, :verdict, :reason

    # detail: is text Squishling wrote itself (a judgment model's choice and probability) and is added to the
    # message. A chat judge's reason is model-written and can quote the input, so it stays out of the message
    # (and the logs); read it from #reason.
    def initialize(candidates:, verdict: nil, reason: nil, detail: nil, models: nil)
      @candidates = candidates
      @verdict = verdict
      @reason = reason
      error = verdict ? "the judge rejected both samples" : "the two samples disagreed"
      error += " (#{detail})" if detail
      raw = candidates.map { |candidate| Result.deep_to_h(candidate) }
      super(errors: [error], raw:, models:)
    end
  end

  # The call spent its token budget (max_total_output_tokens or max_total_input_tokens) before any attempt was
  # accepted, so no further request was made. limit names the budget that was reached, max its value, and used the
  # tokens spent so far ({ input_tokens:, output_tokens: }). errors starts with the budget line, then the validation
  # errors of the last rejected output, which is in raw (nil when no output had been rejected, e.g. the samples were
  # valid but the judge could not run). Like any InvalidOutputError it goes to squish_fallback.
  class BudgetExhaustedError < InvalidOutputError
    attr_reader :limit, :max, :used

    def initialize(limit:, max:, used:, errors: [], raw: nil, attempts: nil, models: nil)
      @limit = limit
      @max = max
      @used = used
      spent = used.fetch(:"#{limit.to_s.delete_prefix('max_total_')}")
      super(errors: ["token budget exhausted: #{spent} of #{max} #{limit} used", *errors], raw:, attempts:, models:)
    end
  end

  # The LLM call itself failed (server error, timeout, connection; a rate limit is the RateLimitError subclass) after
  # the adapter's own HTTP retries. #cause is the adapter's: a sanitized stand-in (Adapter::ProviderFailure) for a
  # provider exception that carries a response body, or the transport error itself when it carries none.
  class LLMError < Error; end

  # The provider rate limited the request (HTTP 429) after the adapter's own HTTP retries. An LLMError, so a
  # rescue of that (or squish_fallback) still catches it, but one that doesn't spend the rest of its step's attempts:
  # another request to the same model would land in the same quota window, so the escalation moves on to its next
  # step instead, and the error is raised when there is none. retry_after is the provider's own wait in seconds (a
  # Numeric, capped at an hour) when it sent a Retry-After header, otherwise nil, so a background job can requeue
  # with it.
  class RateLimitError < LLMError
    attr_reader :retry_after

    def initialize(message = nil, retry_after: nil)
      unless retry_after.nil? || seconds?(retry_after)
        raise ArgumentError, "retry_after must be nil or a non-negative number of seconds, got #{retry_after.inspect}"
      end

      @retry_after = retry_after
      super(message)
    end

    private

    # A finite, non-negative real number (not NaN, infinite, or a Complex).
    def seconds?(value)
      value.is_a?(Numeric) && value.real? && value.to_f.finite? && !value.negative?
    end
  end

  module Adapter
    # Raised when an adapter is built and the gem it needs isn't installed. A ConfigurationError like any setup mistake,
    # except that a config.adapter list of candidates skips an entry that raises it (see Adapter::Candidates).
    class MissingGemError < ConfigurationError; end
  end
end
