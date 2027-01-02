# frozen_string_literal: true

module Squishling
  # Picks between two disagreeing samples, or rejects both (see Run#judge). The judge is the given judge:
  # step, or else the escalation's next stage after the first. A chat judge answers with a strict verdict
  # schema; a :judgment judge (a System One decision model such as Jev) answers one choice question through
  # the adapter's judgments (RubyLLM's, with the RubyLLM adapter), and its pick counts only at or above
  # min_confidence.
  class Judge
    # The judge kinds: :chat (a chat model answering VERDICT_SCHEMA) and :judgment (a System One decision model
    # through the adapter's judgments). A judge is an escalation step (see ModelPath) plus these keys:
    # type: (default :chat)
    # and, for :judgment, min_confidence: (the probability the chosen candidate needs).
    TYPES = %i[chat judgment].freeze
    STEP_KEYS = %i[type min_confidence].freeze
    DEFAULT_MIN_CONFIDENCE = 0.8

    # Request keys the judgment protocols own (model and input are already reserved params).
    JUDGMENT_RESERVED_PARAMS = %i[state questions].freeze
    private_constant :JUDGMENT_RESERVED_PARAMS

    VERDICT_SCHEMA = {
      "type" => "object",
      "properties" => {
        "verdict" => { "type" => "string", "enum" => %w[a b neither] },
        "reason" => { "type" => "string" }
      },
      "required" => %w[verdict reason],
      "additionalProperties" => false
    }.freeze

    INPUT_NOTE = <<~NOTE
      The input is a JSON object. "input" is what the operation received ("arguments" and, when present,
      "context"); "output_schema" is the format both candidates follow; "candidates" holds "a" and "b".
      Respond only with JSON matching the required schema: your verdict ("a", "b", or "neither") and a short reason.
    NOTE

    CHOICES = {
      a: "Candidate a correctly carries out the purpose for this input (also when both do)",
      b: "Candidate b correctly carries out the purpose for this input",
      neither: "Neither candidate is clearly correct"
    }.freeze

    # What a judge decided: :a, :b, or :neither, with its reason. The detail is text Squishling wrote (nil for a
    # chat judge, whose reason is model-written) and is safe for error messages.
    Verdict = Data.define(:choice, :reason, :detail)

    # Raises when a :judgment judge's step sets a key its protocol owns. A chat judge isn't limited by it. Internal.
    def self.check_judgment_params!(step, label)
      Params.reject_reserved!(step[:params] || {}, JUDGMENT_RESERVED_PARAMS, label)
    end

    # judge: is a normalized judge step (see Harness::JudgedSquishsum) or nil for the escalation's next stage,
    # instructions: a String, a Proc evaluated against the receiver, or nil for the default prompt.
    # files: the call's Images and Documents, which a chat judge is sent with the input; a :judgment judge can't take
    # them.
    def initialize(definition:, receiver:, client:, judge:, instructions:, path:, purpose:, payload:, escalate:,
      log_failure:, guard:, budget_check:, harness_type:, next_attempt:, files: [])
      @definition = definition
      @receiver = receiver
      @client = client
      @judge = judge
      @instructions = instructions
      @files = files
      check!
      check_judgments!
      @guard = guard
      @budget_check = budget_check
      @next_attempt = next_attempt
      @harness_type = harness_type
      @purpose = purpose
      @payload = payload
      @escalate = escalate
      @log_failure = log_failure
      @steps = resolve_steps(path)
      @client.check_adapters!(@steps, @files)
    end

    # The judge's first attempt, for logs and DisagreementError#models.
    def step
      @steps.first
    end

    # The Verdict for the two candidates: :a or :b for the chosen one, or :neither.
    def verdict(first, second)
      @guard.call
      candidates = { a: Schema.plain(first), b: Schema.plain(second) }
      judgment? ? judgment(candidates) : chat(candidates)
    end

    private

    # What Run#judge was given. A harness declaration is checked earlier, with its own messages.
    def check!
      label = "#{@definition.label}: judge"
      if @judge
        type = @judge.fetch(:type)
        unless TYPES.include?(type)
          raise ConfigurationError, "#{label} type: must be one of #{TYPES.join(', ')}, got #{type.inspect}"
        end

        if type == :chat && @judge.key?(:min_confidence)
          raise ConfigurationError, "#{label} min_confidence: only applies to type: :judgment judges"
        end

        minimum = @judge.fetch(:min_confidence, DEFAULT_MIN_CONFIDENCE)
        unless minimum.is_a?(Numeric) && minimum.between?(0, 1)
          raise ConfigurationError, "#{label} min_confidence: must be a number from 0 to 1, got #{minimum.inspect}"
        end
      end
      return if @instructions.nil? || @instructions.is_a?(Proc) || non_blank_string?(@instructions)

      raise ConfigurationError, "#{label} instructions must be a non-blank String or a Proc"
    end

    # Raised before any request, like the rest of the judge's checks.
    def check_judgments!
      return unless judgment?

      self.class.check_judgment_params!(@judge, "#{@definition.label}: judge")
      if @files.any?
        kind = @files.all?(Image) ? "images" : "files"
        raise ConfigurationError, "#{@definition.label}: judge type: :judgment can't see the call's #{kind}; use " \
                                  "type: :chat"
      end
      return if @client.judgments?(judgment_steps(@judge).first)

      raise ConfigurationError, "#{@definition.label}: judge type: :judgment needs an adapter that supports " \
                                "judgments (the judge's adapter doesn't); use type: :chat or the :ruby_llm adapter"
    end

    def non_blank_string?(value)
      value.is_a?(String) && !value.strip.empty?
    end

    # A judgment is not a chat, so it has nothing to cache whatever its step says.
    def judgment_steps(judge)
      ModelPath.steps([judge], provider: nil, params: {}).map { |step| step.with(cache: false) }
    end

    def judgment?
      @judge&.fetch(:type) == :judgment
    end

    # A declared judge brings its own model and provider. A chat judge gets the method's generation params
    # under its own, like any escalation step; a judgment judge sends only its own params, as provider options.
    def resolve_steps(path)
      if (judge = @judge)
        return judgment_steps(judge) if judge[:type] == :judgment

        return ModelPath.steps([judge], provider: nil, params: @definition.params, cache: @definition.cache,
          code_fence: @definition.code_fence)
      end

      rest = path.drop_while { |step| step == path.first }
      if rest.empty?
        raise ConfigurationError, "#{@definition.label}: the #{@harness_type} harness needs a judge: or a second " \
                                  "escalation step to judge with"
      end

      rest.take_while { |step| step == rest.first }
    end

    def chat(candidates)
      prompt = Invoker::Prompt.new(
        instructions: "#{judge_instructions}\n\nThe operation's purpose:\n<purpose>\n#{@purpose}\n" \
                      "</purpose>\n\n#{INPUT_NOTE}#{Invoker.file_notes(@files)}",
        schema: Schema.for(VERDICT_SCHEMA), input: candidates_json(candidates), role: :judge, files: @files
      )
      result = @escalate.call(@steps, prompt)
      Verdict.new(choice: result[:verdict].to_sym, reason: result[:reason], detail: nil)
    end

    # A candidate may sit at JSON's own nesting limit (a reply is parsed up to it), and the wrapper around it goes two
    # levels past, so generating has no limit of its own: the depth is already bounded by what was parsed.
    def candidates_json(candidates) = JSON.generate(state(candidates), max_nesting: false)

    def judgment(candidates)
      input = { purpose: @purpose, **state(candidates) }
      questions = { winner: { type: :choice, instructions: judge_instructions, options: CHOICES } }
      answer = judge_with_retries(input, questions)[:winner]
      unless answer.respond_to?(:choice) && answer.respond_to?(:probabilities)
        raise InvalidOutputError.new(errors: ["the judgment didn't answer the winner question"], source: "Judge")
      end

      interpret(answer.choice.to_s.to_sym, answer.probabilities)
    end

    # The threshold is checked on the exact probability; it's rounded only for the reason text.
    def interpret(choice, probabilities)
      probability = probabilities.to_h.find { |key, _| key.to_s == choice.to_s }&.last.to_f
      minimum = @judge.fetch(:min_confidence, DEFAULT_MIN_CONFIDENCE)
      shown = probability.round(3)
      picked = %i[a b].include?(choice)
      if picked && probability >= minimum
        text = "chosen with probability #{shown}"
        return Verdict.new(choice:, reason: text, detail: text)
      end

      text =
        if choice == :neither then "the judge chose neither (probability #{shown})"
        elsif picked then "the judge chose #{choice} with probability #{shown}, below min_confidence #{minimum}"
        else "the judge returned an unrecognized choice (probability #{shown})"
        end
      Verdict.new(choice: :neither, reason: text, detail: text)
    end

    # A judgment always matches its questions, so only a failed request (LLMError) moves on to the next attempt, and a
    # rate limit skips the rest of its step's attempts, as in an escalation.
    def judge_with_retries(input, questions)
      attempt = 1
      made = 0
      loop do
        @budget_check.call(attempts: made)
        made += 1
        return @client.wrapped_judgment(input, questions:, step: @steps[attempt - 1], attempt:, attempts: @steps.size)
      rescue LLMError => e
        following = @next_attempt.call(@steps, attempt, e.is_a?(RateLimitError))
        raise unless following

        @log_failure.call(:judge, attempt, @steps, e.message, following:)
        attempt = following
      end
    end

    def state(candidates)
      # The schema the samples were sent (with an experiment challenger's field descriptions).
      { input: @payload, output_schema: @definition.call_schema.llm_schema["schema"], candidates: }
    end

    def judge_instructions
      value = @instructions || Harness::DEFAULT_JUDGE_INSTRUCTIONS
      value = @receiver.instance_exec(&value) if value.is_a?(Proc)
      return value if value.is_a?(String) && !value.strip.empty?

      raise ConfigurationError, "#{@definition.label}: the judge_instructions proc must return a non-blank String"
    end
  end
end
