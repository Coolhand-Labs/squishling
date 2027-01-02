# frozen_string_literal: true

module Squishling
  # One squished call, as a harness sees it (see Harness::Base): the primitives that ask the model for outputs,
  # and everything they do for free: model, provider, and params resolution, schema and squish_validate checks,
  # retries in the same chat, escalation, squawk reports, and Squishling's own errors when attempts run out.
  # Each returns typed results, the same type as the hardened path.
  #
  # A stage is the attempts of one escalation step (a model with its attempts:), as an Array of
  # ModelPath::Step. Primitives take stages, or anything that declares one (a model name or a step Hash).
  #
  # Primitives must be called from the thread that runs the harness. Only the provider requests inside them run
  # on other threads; parsing, validation, and every callback (squish_validate, compare:, procs) stay on this one.
  class Run
    include Messages
    include Rejections
    include Reports

    private_constant :Messages, :Rejections, :Reports

    # One of #samples' outputs, between rounds. accepted is [result, origin], rejected [raw content, errors].
    Sample = Struct.new(:name, :stage, :chat, :rejected, :accepted, :reask, :retry_reason)

    SAMPLE_NAMES = ("a".."z").to_a.freeze
    # What a round found out about one sample, before anything is reported: the reply (nil when the request failed),
    # the error (a failed request, or the rejected reply's InvalidOutputError; nil when accepted), whether the reply
    # repeated the rejected one, whether no attempt follows it, and whether it was let through in a code fence.
    Check = Struct.new(:sample, :response, :error, :repeated, :terminal, :fenced)
    private_constant :Sample, :SAMPLE_NAMES, :Check

    attr_reader :receiver, :inputs, :steps, :call_id

    def initialize(definition:, receiver:, inputs:, prompt:, payload:, purpose:, harness:, call_id: nil)
      @definition = definition
      @receiver = receiver
      @inputs = inputs
      @prompt = prompt
      @payload = payload
      @purpose = purpose
      @harness = harness
      @steps = definition.escalation_path(receiver, inputs).freeze
      @call_id = call_id || SecureRandom.uuid
      @client = LLMClient.new(definition.label, purpose:, harness: harness.type, handed_off: definition.handed_off,
        budget: definition.budget, call_id: @call_id, apprentice: definition.apprentice_run, trial: definition.trial,
        experiment: definition.experiment_tags.except(:rescued))
      @client.check_adapters!(@steps, prompt.files)
      @output_check = OutputCheck.new(definition, receiver, inputs)
      @owner = Thread.current
      @produced = {}.compare_by_identity
    end

    # Whether value is a result one of this run's primitives returned (not one built by hand). By identity, so it
    # tells results that are objects (the typed Data of an object schema) apart; a schema that isn't an object
    # returns the bare JSON value, and an immediate such as 1 or true is the same object in every run.
    def produced?(value)
      @produced.key?(value)
    end

    # The LLMClient::Origin of a result this run produced, or nil. Internal (an apprentice's review names the request).
    def origin(value) = @produced[value]

    # The ids of the requests this run made, and the tokens of their responses by kind (see TokenCount). Internal (an
    # apprentice's review reports them).
    def request_ids = @client.request_ids
    def tokens = @client.tokens

    # The squished method, as "Class#method".
    def label = @definition.label

    # The escalation's steps grouped into stages: runs of identical consecutive steps, the attempts of one model.
    def stages
      @stages ||= steps.slice_when { |before, after| before != after }.map(&:freeze).freeze
    end

    # A stage from a model name or a step Hash (model:, provider:, params:, attempts:, forward_rejected:,
    # retry_temperature:, code_fence:), the way a judge step is resolved: it keeps its own provider, and its params
    # merge over the method's.
    # A stage (an Array of steps) is returned as is, and a single step is a stage of one attempt. A step's adapter
    # must be configured, which is checked here, before the stage makes a request.
    def stage(declaration)
      declared_stage(declaration).tap { |steps| @client.check_adapters!(steps, @prompt.files) }
    end

    def declared_stage(declaration)
      return checked_stage([declaration]) if declaration.is_a?(ModelPath::Step)

      if declaration.is_a?(Array)
        return checked_stage(declaration) if declaration.any? && declaration.all?(ModelPath::Step)

        raise ConfigurationError, "#{label}: a stage is the steps of one model, got #{declaration.inspect}"
      end

      step = Harness::OptionTypes.check(:step, declaration, label, :"harness step")
      ModelPath.steps([step], provider: nil, params: @definition.params, cache: @definition.cache,
        code_fence: @definition.code_fence).freeze
    end

    # Makes each attempt of the stages in order (the escalation's steps when none are given) until an output
    # passes the schema and squish_validate. Raises BudgetExhaustedError instead of making an attempt once the
    # call's token budget (see Budget) is spent. Consecutive attempts on the same step continue the same chat, so the
    # model sees what it got wrong; a new step starts a fresh chat told about the last rejected output (unless
    # the step sets forward_rejected: false). A retry that repeats the rejected output it was just told about gives
    # up on the rest of its step's attempts. Raises InvalidOutputError, or LLMError, when the last attempt fails.
    def escalate(*stages)
      owner!
      path = stages.empty? ? steps : stages.flat_map { |declared| stage(declared) }
      escalate_with(path, @prompt)
    end

    # One sample per stage (the attempts of one model), each asked on its own chat, each retried per its stage's
    # attempts like #escalate, with the requests of every round sent concurrently. Returns the outputs in order.
    # Samples are named "a", "b", ... in squawk reports. When a sample fails for good, the rest of its round is still
    # recorded (squawk, outer-loop agent) before the first terminal error is raised, and a result counts as produced
    # only once this returns.
    def samples(stages)
      owner!
      raise ConfigurationError, "#{label}: samples takes an Array of stages" unless stages.is_a?(Array)

      stages = stages.map { |declared| stage(declared) }
      raise ConfigurationError, "#{label}: samples needs at least one stage" if stages.empty?
      if stages.size > SAMPLE_NAMES.size
        raise ConfigurationError, "#{label}: samples takes at most #{SAMPLE_NAMES.size} stages"
      end

      if (mixed = stages.find { |sample_stage| sample_stage.uniq.size > 1 })
        raise ConfigurationError, "#{label}: a sample is asked on one model, so its stage can't mix steps " \
                                  "(got #{mixed.map(&:display_name).join(', ')})"
      end

      samples = stages.zip(SAMPLE_NAMES).map { |sample_stage, name| Sample.new(name, sample_stage) }
      models = []
      (1..stages.map(&:size).max).each do |attempt|
        pending = samples.reject(&:accepted)
        break if pending.empty?

        check_budget!(attempts: attempt - 1, models:, rejected: pending.filter_map(&:rejected).last)
        models.concat(round(pending, attempt))
      end
      results(samples)
    end

    # A judge that picks between two outputs (see Judge#verdict, which returns a Judge::Verdict), or rejects
    # both. judge: is a model name or a Hash with model:, provider:, params:, and attempts: (as an escalation
    # step, without priority:), plus type: :chat (default) or :judgment and, for :judgment, min_confidence:.
    # Without one, the judge is the escalation's next stage after the first. instructions: is a String, or a
    # Proc evaluated against the receiver, replacing Harness::DEFAULT_JUDGE_INSTRUCTIONS. The judge is resolved
    # here, so a missing one raises ConfigurationError before any request is made.
    def judge(judge: nil, instructions: nil)
      owner!
      judge = judge_step(judge) unless judge.nil?
      Judge.new(definition: @definition, receiver: @receiver, client: @client, judge:, instructions:, path: steps,
        purpose: @purpose, payload: @payload, files: @prompt.files, escalate: method(:escalate_with),
        log_failure: method(:log_failure),
        guard: method(:owner!), budget_check: method(:check_budget!), harness_type: @harness.type,
        next_attempt: method(:next_attempt))
    end

    # Whether two outputs agree: compare (a Proc, evaluated against the receiver with the two results and the
    # method's inputs, truthy for agreement) or, without one, whether they are exactly equal.
    # compare is the developer's own code, so its exceptions propagate unwrapped.
    def agree?(first, second, compare = nil)
      owner!
      return Schema.same?(first, second) unless compare

      @receiver.instance_exec(first, second, **@inputs, &compare) ? true : false
    end

    # Logs a warning, "[Squishling] Class#method message", to Squishling.config.logger, if there is one.
    def log(message) = emit(:warn, message)

    private

    # A debug line, like #log's, for what a team may want to count but that needs no attention.
    def log_debug(message) = emit(:debug, message)

    def emit(level, message)
      Squishling.config.logger&.public_send(level, "[Squishling] #{label} #{message}")
    end

    # Steps made or changed by hand get the params checks a declared step does (no reserved keys).
    def checked_stage(stage)
      stage.each { |step| Params.normalize(step.params, "#{label} harness step params") }
      stage.frozen? ? stage : stage.dup.freeze
    end

    # A judge declaration as the escalation step Judge takes: one step (no priority:), with its type.
    def judge_step(declaration)
      step = ModelPath.normalize_step(declaration, "#{label} judge", extras: Judge::STEP_KEYS)
      ModelPath.single_step!(step, "#{label} judge: a judge is one step, so it")

      type = step.fetch(:type, :chat)
      type = :chat if type.nil?
      step.merge(type: type.is_a?(String) ? type.to_sym : type)
    end

    def owner!
      return if Thread.current.equal?(@owner)

      raise ConfigurationError, "#{label}: a harness must call its run's primitives from the thread it runs on"
    end

    # Makes each attempt of the path until an output passes (see #escalate). The judge's prompt (role :judge)
    # skips squish_validate and names the judge in errors and logs.
    def escalate_with(path, prompt)
      chat = nil
      rejected = nil # [raw content, errors] of the last invalid output
      models = []
      attempt = 1

      while attempt <= path.size
        check_budget!(attempts: models.size, models:, rejected:)
        step = path[attempt - 1]
        models << step.model
        reask = !chat.nil? && step == path[attempt - 2]
        if reask
          message = retry_message(rejected.last)
        else
          chat = start_chat(step, prompt)
          message = fresh_message(step, prompt.message, rejected)
        end

        begin
          response = @client.ask(chat, message, step, attempt:, attempts: path.size, role: prompt.role, reask:)
        rescue LLMError => e
          # A rate limit is no use retrying on the same model, so it moves on to the next step (see #next_attempt).
          following = next_attempt(path, attempt, e.is_a?(RateLimitError))
          squawk(prompt, path, attempt, nil, e, reask:, final: following.nil?)
          raise unless following

          # A failed request starts the next attempt in a fresh chat, as a new step does.
          chat = nil
          log_failure(prompt.role, attempt, path, e.message, following:)
          attempt = following
          next
        end

        result, errors, fenced = check_output(response, prompt, step)
        if errors.empty?
          squawk(prompt, path, attempt, response, nil, reask:, fenced:)
          return produce(result, prompt, @client.origin_of(response))
        end

        repeated = reask && response.content == rejected.first
        following = next_attempt(path, attempt, repeated)
        error = invalid_output(response, errors, models.size, models.dup, prompt.role == :judge ? "Judge" : "LLM")
        squawk(prompt, path, attempt, response, error, reask:, repeated:, fenced:, final: following.nil?)
        report_rejection(response, error, path, attempt, role: prompt.role)
        raise error unless following

        rejected = [response.content, error.errors]
        log_failure(prompt.role, attempt, path, rejection_reason(error.errors, response), following:, repeated:)
        attempt = following
      end
    end

    # The output check of one reply: [typed result, errors, fenced]. A reply in a code fence that the step let through
    # is logged (debug, never the reply) and reported to squawk as code_fence: true, so a team can see how often a
    # model fences its reply.
    def check_output(response, prompt, step)
      result, errors, fenced = @output_check.call(response.content, prompt, code_fence: step.code_fence)
      log_debug("#{step.display_name} replied in a code fence, which code_fence: true accepts") if fenced
      [result, errors, fenced]
    end

    # One round of #samples: the pending samples' requests, sent concurrently, then each outcome recorded.
    def round(pending, attempt)
      steps = pending.map { |sample| sample.stage[attempt - 1] }
      jobs = pending.zip(steps).map do |sample, step|
        message = sample_message(sample, step)
        chat = sample.chat
        attempts = sample.stage.size
        reask = sample.reask
        -> { @client.ask(chat, message, step, attempt:, attempts:, role: :sample, sample: sample.name, reask:) }
      end
      outcomes = @client.concurrently(jobs, steps)
      # A setup mistake (or anything that isn't a failed request) ends the call, whichever sample hit it.
      fatal = outcomes.map(&:last).find { |error| error && !error.is_a?(LLMError) }
      raise fatal if fatal

      checked = pending.zip(outcomes).map { |sample, outcome| check(sample, outcome, attempt) }
      ending = checked.any?(&:terminal)
      checked.each { |one| report(one, attempt, ending) }
      settle(pending, checked.select(&:terminal).map(&:error), attempt)
      steps.map(&:model).uniq
    end

    # The next message for a sample: a retry in its chat after invalid output, otherwise a fresh chat.
    def sample_message(sample, step)
      sample.reask = !sample.chat.nil?
      return retry_message(sample.rejected.last) if sample.reask

      sample.chat = start_chat(step, @prompt)
      fresh_message(step, @prompt.message, sample.rejected)
    end

    # The samples' results, produced only once every sample has passed: a result #samples never returned can't name
    # the request behind a later one. (The same value can come from both: true is one object.)
    def results(samples) = samples.map { |sample| produce(sample.accepted.first, @prompt, sample.accepted.last) }

    # Remembers a result of the method's own output (a judge's verdict isn't one), so a harness can only return
    # what a primitive produced.
    def produce(result, prompt, origin)
      # The first result produced keeps the value: false, nil and true are one object, so two agreeing samples of them
      # would otherwise name the later one's request, though the harness returns the first.
      @produced[result] ||= origin unless prompt.role == :judge
      result
    end

    def start_chat(step, prompt)
      @client.chat(step, instructions: prompt.instructions, schema: prompt.schema.llm_schema, files: prompt.files)
    end

    # following is the attempt that comes next, which is not the next one when a repeated reply skips ahead.
    def log_failure(role, attempt, path, reason, following: attempt + 1, repeated: false)
      step = path[attempt - 1]
      next_step = path[following - 1]
      action = next_step == step ? "retrying" : "escalating to #{next_step.display_name}"
      who = role ? "#{role} attempt" : "attempt"
      reason = "it repeated the rejected reply: #{reason}" if repeated
      log("#{who} #{attempt} of #{path.size} (#{step.display_name}) failed, #{action}: #{reason}")
    end
  end
end
