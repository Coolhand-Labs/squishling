# frozen_string_literal: true

module Squishling
  # A squished method's settings, with per-method overrides falling back to class-level defaults.
  # `for_call` layers one call's `squish!` overrides on top.
  class Definition
    include Layering
    include ApprenticeTags
    include Experiment::Arms
    include FailureContext::Carrier

    # Matches the keys a squish! context: Hash may use.
    NAME_KEY = ->(key) { key.is_a?(String) || key.is_a?(Symbol) }

    # One attempt on RubyLLM's default model, when no level declares a model.
    DEFAULT_STEP = { model: nil, attempts: 1, forward_rejected: true }.freeze
    # The path when no level declares a model: one attempt on the adapter's default model.
    DEFAULT_PATH = [DEFAULT_STEP].freeze

    # apprentice_run is true for the definition an apprentice's shadow run uses (see #for_apprentice).
    attr_reader :klass, :name, :call_context, :handed_off, :apprentice_run

    def initialize(klass:, name:, purpose: nil, append_to_purpose: nil, output_schema: nil, model: nil,
      provider: nil, params: nil, cache: nil, code_fence: nil, harness: nil, guards: nil, fallback: nil,
      validator: nil, sanitizer: nil, squawk: nil, squawk_on: nil, budget: nil, apprentice: nil, call_id: nil,
      call_context: {}, handed_off: false)
      @klass = klass
      @name = name
      @purpose = purpose
      @append_to_purpose = append_to_purpose
      @output_schema = output_schema
      @model = model
      @provider = provider
      @params = params
      @cache = cache
      @code_fence = code_fence
      @harness = harness
      @guards = guards
      @fallback = fallback
      @validator = validator
      @sanitizer = sanitizer
      @squawk = squawk
      @squawk_on = squawk_on
      @budget = budget || {}
      @apprentice = apprentice
      @call_id = call_id
      @call_context = call_context
      @handed_off = handed_off
      @apprentice_run = false
    end

    # This definition with one call's overrides on top. The output schema, guards, fallback, and validator
    # can't be overridden: the call must still return the method's result type.
    def for_call(purpose: nil, append_to_purpose: nil, context: nil, model: nil, escalation: nil,
      provider: nil, params: nil, cache: nil, harness: nil, max_total_output_tokens: nil,
      max_total_input_tokens: nil)
      check_context!(context)
      # handed_off: only a hand-off (squish!, or the hardened path's) builds a definition this way; it is not part of a
      # declared one.
      overlay("squish!", { purpose:, append_to_purpose:, model:, escalation:, provider:, params:, cache:, harness:,
                           max_total_output_tokens:, max_total_input_tokens: }, context:, handed_off: true)
    end

    def label = "#{klass}##{name}"

    # The id of one call (see CallId): the one the caller gave (supplied, from Squishling.with_call_id), else what the
    # method's (or its class's) call_id: declaration gives, else nil, for a generated UUID.
    def call_id_for(receiver, inputs, supplied = nil)
      supplied || CallId.declared(call_id_source, receiver, inputs, label)
    end

    # The call_id: declaration the method resolves to (its own over its class's).
    def call_id_source = @call_id.nil? ? klass.squishling_call_id : @call_id

    # The system prompt: the purpose, then each append_to_purpose section.
    def purpose(receiver)
      value = declared_purpose
      value = receiver.instance_exec(&value) if value.is_a?(Proc)
      return value if value.nil? || value.empty?

      [value, *Appendices.render(append_to_purpose, receiver, label)].join("\n\n")
    end

    def append_to_purpose
      Appendices.resolve(klass.squishling_append_to_purpose + (@append_to_purpose || []))
    end

    def schema
      raw = @output_schema || klass.output_schema
      raw && Schema.for(raw)
    end

    # One ModelPath::Step per attempt, from the first level (method, class, or config) that declares a model
    # or escalation, or a single attempt on the adapter's default model. A provider travels with the model declared
    # at the same level, so a per-method Anthropic model never inherits a class-level OpenAI provider. Models
    # tied on priority are rotated by this method's call count (see Rotation). Steps whose include_when: is falsy
    # for this call's inputs are left out, so a tier rotates only between its eligible models. advance: false looks
    # at the turn the next call will get without counting this one (a prompt preview).
    def escalation_path(receiver, inputs, advance: true)
      declared, provider = declared_path
      eligible = ModelPath.eligible(declared, receiver, inputs, label)
      # Counted when the declared path rotates (so a call that excludes some models doesn't skew the others'
      # rotation) or when this call's eligible steps do (an excluded rotate: false step no longer pins its tier).
      rotates = ModelPath.rotating?(declared) || ModelPath.rotating?(eligible)
      turn = if rotates
        advance ? Rotation.advance(klass, name) : Rotation.peek(klass, name)
      else
        0
      end
      ModelPath.steps(eligible, provider:, params:, cache:, code_fence:, turn:)
    end

    # The steps and provider of the first level (method, class, or config) that declares a model or escalation, or
    # the default step, before any call's include_when: filtering.
    def declared_path
      config = Squishling.config
      entries, provider = [[@model, @provider], [klass.squishling_model_path, klass.squishling_provider],
                           [config.default_model_path, config.default_provider]].find(&:first)
      [entries || DEFAULT_PATH, provider]
    end

    # Whether a purpose is declared for this method or its class (a Proc one can't be evaluated without a receiver).
    def purpose_declared?
      value = declared_purpose
      value.is_a?(Proc) || !(value.nil? || value.empty?)
    end

    # The names the method's inputs are sent under (see #bind_arguments), and whether any keyword may be an input:
    # there is no implementation to name them, it takes **, or has a parameter with no name to send it under.
    def input_names
      names = parameters.filter_map { |type, param| input_name(type, param) }
      any_keyword = !implemented? || parameters.any? do |type, param|
        type == :keyrest || (Squawk::POSITIONAL_TYPES.include?(type) && param.nil?)
      end
      [names, any_keyword]
    end

    # How the escalation is used (see Harness): the method's, the class's, the configured default, or :escalation.
    def harness
      @harness || klass.squishling_harness || Squishling.config.default_harness || Harness::DEFAULT
    end

    # Generation params: config defaults, overridden key by key by the class, then by the method.
    def params
      Params.resolve(Squishling.config.default_params, klass.squishling_params, @params)
    end

    # Prompt caching: false, or the options to ask the provider for (see Cache). The config default, overridden by the
    # class, then the method (and a squish! call).
    def cache = Cache.resolve(Squishling.config.default_cache, klass.squishling_cache, @cache)

    # Whether a reply in a markdown code fence is accepted (see CodeFence): false unless the method, its class, or
    # config.default_code_fence says true, the nearest declaration winning. An escalation step's own code_fence:
    # replaces it for that step.
    def code_fence = CodeFence.resolve(Squishling.config.default_code_fence, klass.squishling_code_fence, @code_fence)

    # The token limits of one call (see Budget): config defaults, overridden limit by limit by the class, then by the
    # method (and a squish! call).
    def budget
      Budget.resolve(Squishling.config.default_budget, klass.squishling_budget, @budget)
    end

    # Extra output checks run on schema-valid LLM results (see ClassMethods#squish_validate).
    def validator
      @validator || klass.squishling_validator
    end

    # The sanitizers a call runs, in order: the configuration's, each class in the chain (see
    # ClassMethods#squish_sanitize), then the method's, from every declaration of it down the class chain (a
    # redeclaration doesn't drop an earlier one's). All of them run.
    def sanitizers = [*Squishling.config.sanitizers, *klass.squishling_sanitizers, *@sanitizer].compact

    # The squish_fallback handler: the method's, else the class's (nil when there is none). A challenger that answers
    # the call differently has none: the champion answers when it fails (see Experiment::Trial).
    def fallback
      return if @arm == :challenger && @trial&.challenging? && @trial.exposed?

      @fallback || klass.squishling_fallback
    end

    # The observability hook: the method's, else the class's, else the configured one. `false` at a level
    # silences the levels above it.
    def squawk = squawk_setting || nil

    # Whether `squawk: false` (the method's, else the class's, else the configuration's) silences reports for this
    # method. It also keeps them from an outer-loop agent's report (see OuterLoopAgent.reporter).
    def squawk_silenced? = squawk_setting == false

    # Which attempts reach the hook (see Squawk): the method's, else the class's, else the configured one.
    def squawk_on
      [@squawk_on, klass.squishling_squawk_on, Squishling.config.squawk_on].find { |on| !on.nil? }
    end

    def context_names
      klass.squishling_context_names
    end

    # The apprentice settings (see Apprentice) the method runs with, or nil when apprentice mode is off for it: the
    # method's, merged over the class's.
    def apprentice
      Apprentice.resolve(klass.squishling_apprentice, @apprentice)
    end

    # Whether the method itself (not its class) turns apprentice mode on.
    def apprentice_declared?
      !(@apprentice.nil? || @apprentice == false)
    end

    # The routing guards (see Guards): the method's when:, else the class's squish_when. An empty list is no guards.
    def guards
      @guards.nil? ? klass.squishling_guards : @guards
    end

    # Whether the method has an implementation (otherwise every call goes to the LLM).
    def implemented?
      !Wrapper.implementation(klass.instance_method(name)).nil?
    end

    # The first guard that sends this call to the LLM, or nil when the hardened path takes it.
    def firing_guard(receiver, inputs)
      guards.find { |guard| Guards.fires?(guard, receiver, inputs) }
    end

    # Runs the LLM path. When the LLM fails (InvalidOutputError or LLMError) and a fallback is
    # declared, the fallback's return value is used instead, coerced like a hardened return.
    # supplied is the CallId::Handle that gave the call its id (Squishling.with_call_id), told the accepted request.
    def invoke_llm(receiver, inputs, call_id: nil, supplied: nil)
      Invoker.new(self, receiver, inputs, call_id: call_id_for(receiver, inputs, call_id), supplied:).call
    rescue InvalidOutputError, LLMError => e
      handler = fallback
      raise unless handler

      Squishling.config.logger&.warn("[Squishling] #{label} LLM failed, using fallback: #{e.message}")
      coerce(receiver.instance_exec(e, **inputs, &handler)).tap { @trial&.fallback_answered! }
    end

    # Hardened-path and fallback return values: with an output_schema, every value is validated and
    # typed like an LLM result. Without one, the value passes through untouched.
    def coerce(value)
      schema ? build_result(value, squished: false) : value
    end

    # A result of this schema's own class passes through; any other result is re-validated via to_h, against the
    # schema a hardened result is checked against (see Experiment::Arms#result_schema).
    def build_result(attrs, squished:)
      raise ConfigurationError, "#{label} has no output_schema" unless schema
      return attrs if schema.result_class && attrs.is_a?(schema.result_class)

      attrs = attrs.to_h if attrs.is_a?(Result::Instance)
      data, errors = jsonify_return(attrs)
      errors = InvalidOutputError::Detail.from(result_schema.validate(data), :schema) if errors.empty?
      raise InvalidOutputError.new(errors:, raw: attrs, source: "Deterministic") if errors.any?

      schema.build(data, squished:)
    end

    # Map positional and keyword arguments onto the original method's parameter names, as Ruby binds them: required
    # positionals (a trailing one after an optional or a splat included) are reserved first, optionals take the
    # surplus in order, and a splat gets what remains. Keywords given to a method that declares none are one last
    # positional Hash. A positional with no name (a destructuring parameter, or one beyond the declared parameters) is
    # sent as arg0, arg1, ...
    def bind_arguments(args, kwargs)
      args, kwargs = Wrapper.fold_keywords(parameters, args, kwargs)
      positional = args.dup
      bound = {}
      unnamed = 0

      each_bindable_parameter(args.size) do |type, param, surplus|
        case type
        when :req, :opt
          next if positional.empty?

          bound[param || :"arg#{unnamed}"] = positional.shift
          unnamed += 1 unless param
        when :rest
          bound[input_name(type, param)] = positional.shift(surplus)
        end
      end
      positional.each_with_index { |value, index| bound[:"arg#{unnamed + index}"] = value }

      bound.merge(kwargs)
    end

    private

    # Reserve required positionals first. Optionals take the surplus in order, and a rest parameter gets what remains.
    # Required parameters are always yielded, so too few arguments fill the leading ones; an optional not given is not.
    # A rest parameter follows every optional (Ruby allows no optional after it), so by then surplus is what remains.
    def each_bindable_parameter(given)
      params = parameters
      surplus = [given - params.count { |type, _| type == :req }, 0].max
      params.each do |type, param|
        next if type == :opt && surplus.zero?

        surplus -= 1 if type == :opt
        yield type, param, surplus
      end
    end

    # The first level that sets squawk (a hook, or false to silence), nil when none does.
    def squawk_setting = [@squawk, klass.squishling_squawk, Squishling.config.squawk].find { |hook| !hook.nil? }

    def check_context!(context)
      return if context.nil? || (context.is_a?(Hash) && context.each_key.all?(NAME_KEY))

      raise ConfigurationError, "#{label}: squish! context: must be a Hash with String or Symbol keys"
    end

    # Values JSON can't represent (NaN, Infinity, cycles, duplicate keys) are invalid output, not a raw JSON error. The
    # message is fixed text: the generator's own can quote the whole value, which is the caller's data.
    def jsonify_return(attrs)
      [Schema.jsonify(attrs), []]
    rescue JSON::GeneratorError, JSON::NestingError
      [nil, [InvalidOutputError::Detail.new("the return value has something JSON cannot represent (NaN, Infinity, " \
                                            "a cycle, a duplicate key, or nesting past the limit)", :parse)]]
    end

    def declared_purpose
      @purpose || klass.purpose
    end

    def input_name(type, param)
      case type
      when :req, :opt, :key, :keyreq then param
      when :rest then param.nil? || param == :* ? :args : param
      end
    end

    # The implementation's parameters, beneath the prepended wrappers.
    def parameters
      Wrapper.implementation(klass.instance_method(name))&.parameters || []
    end
  end
end
