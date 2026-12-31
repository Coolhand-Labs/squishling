# frozen_string_literal: true

module Squishling
  # The LLM path: sends a squished method's inputs through the configured adapter with structured output.
  class Invoker
    INPUT_NOTE = <<~NOTE
      The input is a JSON object. "arguments" holds the values passed to this operation; "context", when
      present, holds additional state about the caller. Respond only with JSON matching the required schema.
    NOTE

    IMAGE_NOTE = <<~NOTE
      Images are attached to this message. Each {"attached_image": N} value in the input stands for the Nth image.
    NOTE

    DOCUMENT_NOTE = <<~NOTE
      Documents are attached to this message. Each {"attached_document": N} value in the input stands for the Nth document.
    NOTE

    # The most of a rejected output that is forwarded to the next escalation step.
    MAX_FORWARDED_CHARS = 4_000

    # One escalation's request: the system prompt, the output Schema, the first user message, and the files (Images
    # and Documents) that go with it. The judge's role (:judge) skips squish_validate and names the judge in errors
    # and logs. input is the JSON body; preamble is the note that goes ahead of it when the call is told why the
    # hardened path failed (see FailureContext), nil otherwise.
    Prompt = Data.define(:instructions, :schema, :input, :role, :files, :preamble) do
      def initialize(instructions:, schema:, input:, role:, files: [], preamble: nil)
        super
      end

      # The first user message: the preamble, if any, then the input.
      def message = preamble ? "#{preamble}\n\n#{input}" : input

      def images = files.grep(Image)
      def documents = files.grep(Document)
    end

    # What the system prompt says about the placeholders of the files a call sends.
    def self.file_notes(files)
      "#{IMAGE_NOTE if files.any?(Image)}#{DOCUMENT_NOTE if files.any?(Document)}"
    end

    def initialize(definition, receiver, inputs, call_id: nil, supplied: nil)
      @supplied_call_id = call_id
      @supplied = supplied
      @definition = definition
      @receiver = receiver
      @inputs = inputs
    end

    # Everything a Run needs of the call: the prompt, the payload it was built from, and the purpose text.
    Built = Data.define(:prompt, :payload, :purpose)

    # Runs the harness (Definition#harness) over a Run of the call: the harness decides how the escalation is
    # used, and what it returns is checked against the output schema's type. A call that ends on the token budget
    # or a disagreement is reported to squawk once here, as the stop no attempt of its own reported.
    # built is what #prepare returned, when the call's request was built ahead (an apprentice builds it on the
    # caller's thread and runs the call on another).
    def call(built = prepare)
      harness = @definition.harness
      @run = Run.new(definition: @definition, receiver: @receiver, inputs: @inputs, prompt: built.prompt,
        payload: built.payload, purpose: built.purpose, harness:, call_id: @supplied_call_id)
      result = accepted(call_harness(harness, @run), @run, harness)
      request_id = origin(result)&.request_id
      @supplied&.accept!(request_id)
      @definition.trial&.accept!(request_id)
      result
    end

    # The first request the call would make (system prompt, output schema, user message), without making it.
    def prompt
      prepare.prompt
    end

    # What the call sends, built from the purpose (its procs run here) and the payload (the arguments and the
    # squish_context values, read here).
    def prepare
      purpose = @definition.purpose(@receiver)
      schema = @definition.call_schema
      raise ConfigurationError, "#{@definition.label} has no purpose" if purpose.nil? || purpose.empty?
      raise ConfigurationError, "#{@definition.label} has no output_schema" unless schema

      body, files = payload
      instructions = "#{purpose}\n\n#{INPUT_NOTE}#{self.class.file_notes(files)}"
      preamble = FailureContext.note(@definition) if @definition.hardened_failure
      prompt = Prompt.new(instructions:, schema:, input: JSON.generate(body), role: nil, files: files.freeze, preamble:)
      Built.new(prompt:, payload: body.except(*FailureContext::KEYS), purpose:)
    end

    # The id of the call #call made (see OuterLoopAgent::Call#call_id), or nil before it started.
    def call_id
      @run&.call_id
    end

    # Where a result #call returned came from (LLMClient::Origin), or nil.
    def origin(result)
      @run&.origin(result)
    end

    # The ids of the requests #call made (none before it started), and their tokens by kind (nil before it started).
    def request_ids = @run ? @run.request_ids : []
    def tokens = @run&.tokens

    private

    def call_harness(harness, run)
      harness.klass.new.call(run, **harness.options)
    rescue BudgetExhaustedError, DisagreementError => e
      run.report_stop(e)
      raise
    end

    # What a harness returns must be a result its run produced: validated output, typed like the hardened
    # path's results. One built by hand, or a hash, would skip the schema and squish_validate.
    def accepted(value, run, harness)
      return value if run.produced?(value)

      raise ConfigurationError, "#{@definition.label}: the #{harness.type} harness must return a result from " \
                                "its run (escalate, samples, or a judge's pick), got #{value.class}"
    end

    # Only the arguments, the declared squish_context names, and a squish! call's context leave the process, once
    # the sanitizers have had them. Returns the JSON body and the files it sends.
    def payload
      context = @definition.context_names.to_h { |name| [name, context_value(name)] }.merge(@definition.call_context)
      build_payload(@inputs, context)
    rescue InputRejectedError, ConfigurationError => e
      blame_transform(e, context) if context
      raise
    end

    def build_payload(inputs, context)
      tree = @definition.hardened_failure.to_h
      tree[:arguments] = inputs
      tree[:context] = context if context.any?
      Payload.build(tree, @definition.label, sanitizers: @definition.sanitizers, receiver: @receiver)
    end

    # A refusal of a challenger's transformed arguments (see Experiment::Arms#resolved_inputs) is the experiment's,
    # not the call's: when the champion's own inputs go through the same pipeline, the trial is told the error is the
    # transform's, so it reverts to the champion. When they are refused too, or the error isn't from the pipeline at
    # all, it is a mistake the champion would hit as well, and it propagates as usual.
    def blame_transform(error, context)
      trial = @definition.trial
      return unless trial && @definition.arm == :challenger

      trial.input_refused!(error, @inputs) do |original|
        build_payload(original, context)
        true
      rescue StandardError
        false
      end
    end

    def context_value(name)
      return @receiver.send(name) if @receiver.respond_to?(name, true)

      @receiver.instance_variable_get(:"@#{name}")
    end
  end
end
