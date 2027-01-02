# frozen_string_literal: true

module Squishling
  # Class-level DSL available to every squishling class.
  module ClassMethods
    include Experiment::ClassMethods
    include FailureContext::ClassMethods

    DEFAULT_METHOD = :call

    # Set class-wide options in one call:
    #   squishling model: "claude-sonnet-5-5", purpose: "...", output_schema: MySchema
    # model: is a single attempt; escalation: is a list of models tried in order (see ModelPath):
    #   squishling escalation: [{ model: "claude-haiku-4-5", attempts: 2 }, "claude-sonnet-5-5", "claude-opus-5-5"]
    # Pass provider: alongside model: for models missing from RubyLLM's registry (the RubyLLM adapter), e.g.
    #   squishling model: "gpt-7-preview", provider: :openai
    # provider: needs a model: or escalation: (declared on the class), and a subclass's model never inherits its
    # parent's provider.
    # params: are generation params merged over the configured defaults (see Configuration#default_params):
    #   squishling params: { temperature: 0.1, top_p: 0.9 }
    # cache: asks the provider to cache the stable prompt (:system by default, up to the end of the system prompt, see
    # Cache); true caches up to the end of the whole request, false opts the class out, and a Hash such as
    # { scope: :system, ttl: "1h" } passes options through:
    #   squishling cache: false
    # code_fence: true accepts a reply wrapped in a markdown code fence (see CodeFence); by default it is invalid
    # output. A step's own code_fence: in an escalation wins, and false turns off an inherited true:
    #   squishling model: "llama-3.3-70b", code_fence: true
    # append_to_purpose: adds sections after the purpose (see #append_to_purpose):
    #   squishling append_to_purpose: ["The Ruby that handles well-formed input:", self]
    # harness: chooses how the escalation is used (see Harness):
    #   squishling harness: :judged_squishsum
    # max_total_output_tokens:/max_total_input_tokens: cap the tokens one call may use across all its requests
    # (see Budget); false lifts a cap inherited from the parent class or the configuration:
    #   squishling max_total_output_tokens: 25_000
    # squawk: is called after each LLM attempt (narrowed by squawk_on:), and once more when a token budget or a
    # disagreement stops the call, with the raw output (see Configuration#squawk); false silences
    # an inherited one:
    #   squishling squawk: ->(output:, metadata:, error:) { Tracer.record(output, metadata, error) }
    # squawk_on: limits which attempts reach the hook: :all (the default), :rejections, :retries, :final, or a
    # list of them (any one holding runs the hook):
    #   squishling squawk: hook, squawk_on: %i[rejections final]
    # apprentice_mode: returns the hardened result and runs the LLM alongside it, to compare the two (see Apprentice);
    # true, or a Hash of when:, compare:, key:, report:, report_baseline_output: and goal:, and false turns off an
    # inherited one:
    #   squishling apprentice_mode: { when: ->(**) { rand < 0.05 }, report: ->(match:, metadata:, **) { ... } }
    # call_id: names an input whose value is each call's id (see Squishling.with_call_id, which wins for the call it
    # names), or is a Proc that gets the inputs as keywords and returns it; false turns off an inherited one:
    #   squishling call_id: :record_id
    def squishling(model: nil, escalation: nil, provider: nil, params: nil, cache: nil, code_fence: nil, harness: nil,
      purpose: nil, append_to_purpose: nil, output_schema: nil, squawk: nil, squawk_on: nil,
      max_total_output_tokens: nil, max_total_input_tokens: nil, apprentice_mode: nil, call_id: nil)
      path = ModelPath.declare(model, escalation, to_s)
      # A provider belongs to the model declared at the same level. Without a model here it would apply to
      # nothing (the model comes from the config or a parent class), so it is an error unless this class already
      # declared its own.
      if provider && !path && !instance_variable_defined?(:@squishling_model_path)
        raise ConfigurationError, "#{self}: provider: needs a model: or escalation: declared on this class"
      end

      # Stored (even as nil) whenever a model is, so a subclass that declares its own model never inherits a
      # provider meant for its parent's.
      @squishling_model_path = path if path
      @squishling_provider = provider if provider || path
      declare_generation(params, cache, harness)
      declare_code_fence(code_fence)
      self.purpose(purpose) if purpose
      self.append_to_purpose(append_to_purpose) unless append_to_purpose.nil?
      self.output_schema(output_schema) if output_schema
      declare_squawk(squawk, squawk_on)
      declare_budget(max_total_output_tokens, max_total_input_tokens)
      declare_apprentice(apprentice_mode)
      declare_call_id(call_id)
      self
    end

    # The class's (or nearest ancestor's) call_id: declaration (see CallId), nil when none declared it.
    def squishling_call_id
      squishling_lookup(:@squishling_call_id)
    end

    # The class's (or nearest ancestor's) apprentice setting (see Apprentice), nil when none declared it.
    def squishling_apprentice
      squishling_lookup(:@squishling_apprentice)
    end

    # The token limits declared on this class and its ancestors, limit by limit (see Budget).
    def squishling_budget
      squishling_inherited(:squishling_budget, {}).merge(@squishling_budget || {})
    end

    def squishling_squawk
      squishling_lookup(:@squishling_squawk)
    end

    def squishling_squawk_on
      squishling_lookup(:@squishling_squawk_on)
    end

    # The class's (or nearest ancestor's) model or escalation, as normalized steps.
    def squishling_model_path
      squishling_lookup(:@squishling_model_path)
    end

    def squishling_provider
      squishling_lookup(:@squishling_provider)
    end

    # The class's (or nearest ancestor's) cache setting (see Cache), nil when none declared it.
    def squishling_cache
      squishling_lookup(:@squishling_cache)
    end

    def squishling_harness
      squishling_lookup(:@squishling_harness)
    end

    # Generation params merged down the inheritance chain, so a subclass overrides individual keys.
    def squishling_params
      squishling_inherited(:squishling_params, {}).merge(@squishling_params || {})
    end

    # The system prompt. A String, or a Proc evaluated against the instance.
    def purpose(text = nil, &block)
      return squishling_lookup(:@squishling_purpose) if text.nil? && block.nil?

      @squishling_purpose = block || text
    end

    # Sections appended to the system prompt after the purpose, added to by subclasses, `squish`, and
    # `squish!`. Items: Strings; a class or module (`self` for this class) or a method (`instance_method(:call)`),
    # sent as its Ruby source; or a Proc evaluated against the instance. `false` drops inherited items.
    #   append_to_purpose "Here is the Ruby that parses well-formed invoices:", self
    #   append_to_purpose { "This client's invoices are in #{currency}." }
    def append_to_purpose(*items, &block)
      items = items.first if items.size == 1 && items.first.is_a?(Array)
      items += [block] if block
      (@squishling_append_to_purpose ||= []).concat(Appendices.normalize(items, "#{self} append_to_purpose"))
      self
    end

    # Every level's items in declaration order, `false` markers included (see Appendices.resolve).
    def squishling_append_to_purpose
      squishling_inherited(:squishling_append_to_purpose, []) + (@squishling_append_to_purpose || [])
    end

    # The output format: a Schematist::Schema subclass (RubyLLM::Schema with the ruby_llm-schema shim),
    # a raw JSON Schema Hash, or a Schematist DSL block.
    def output_schema(schema = nil, &block)
      return squishling_lookup(:@squishling_output_schema) if schema.nil? && block.nil?

      @squishling_output_schema = block ? FieldValidation.create(&block) : schema
    end

    # Routing guards: a block, or callables such as Guards.unrecognized_lines(:document, known: ...), called with the
    # method's inputs as keywords (a block or Proc is evaluated against the instance). Truthy sends the call to the
    # LLM; all falsy takes the hardened path. Declarations in one class stack, in order, and the first truthy guard
    # routes the call. A subclass that declares any replaces its parent's whole set, and `squish_when false` clears it.
    #   squish_when Guards.unrecognized_lines(:document, known: [/\AInvoice #/, /\ATotal: /])
    #   squish_when { |vendor:, **| !HARDENED_VENDORS.include?(vendor) }
    def squish_when(*guards, &block)
      items = (block ? [*guards, block] : guards).compact
      declared = Guards.normalize(items.size == 1 ? items.first : items, "#{self} squish_when")
      # Only false gives an empty set (Guards.normalize refuses an empty list): it clears, anything else stacks.
      @squishling_guards = declared.empty? ? [] : (@squishling_guards || []) + declared
      self
    end

    # The guards that apply to the class's methods: the nearest class's that declares any.
    def squishling_guards
      squishling_lookup(:@squishling_guards) || []
    end

    # Called with the error and the method's inputs (as keywords) when the LLM path fails with an
    # InvalidOutputError or LLMError, evaluated against the instance. Its return value is used as
    # the result (validated against the schema and typed like a hardened return); re-raise to propagate.
    #   squish_fallback { |error, **inputs| { priority: "medium", team: "support" } }
    def squish_fallback(&block)
      @squishling_fallback = block
    end

    def squishling_fallback
      squishling_lookup(:@squishling_fallback)
    end

    # Extra checks on a result that already matches the schema, called with the typed result and the method's
    # inputs (as keywords), evaluated against the instance. Return nil (or true, "", []) to accept, or error
    # message(s) to reject the output and move on to the next attempt, with the messages fed back:
    #   squish_validate { |result, **| "total must equal the line items" if result.total != result.line_items.sum }
    # A dry-validation style result (responding to success? and errors) is accepted too.
    # It judges LLM output. With `both_paths: true` (or config.validate_both_paths) it judges the hardened path's return
    # too, and a hardened return rejected by it or by the schema goes to the LLM, which gets the draft and the problems:
    #   squish_validate(both_paths: true) { |result, **| ProposalChecks.problems(result) }
    # `both_paths: false` keeps a class to the LLM whatever the config says; `both_paths:` alone, with no block,
    # changes only that and keeps the check declared above.
    def squish_validate(both_paths: nil, &block)
      Configuration.boolean!("#{self} squish_validate both_paths:", both_paths) unless both_paths.nil?

      @squishling_validator = block if block || both_paths.nil?
      @squishling_both_paths = both_paths unless both_paths.nil?
    end

    def squishling_validator
      squishling_lookup(:@squishling_validator)
    end

    # true, false, or nil (defer to config.validate_both_paths), from the class or its nearest ancestor.
    def squishling_both_paths
      squishling_lookup(:@squishling_both_paths)
    end

    # Filters or rewrites everything a call would send (the arguments, squish_context values, and a squish! call's
    # context:) before any request, evaluated against the instance: a de-identifier for health data, a converter for a
    # fax's TIFF, a scan for malware. It is offered every node of the input, parents first, and returns what the model
    # gets instead. The block takes the keywords it needs: value (a Hash, Array, String, number, nil, or a
    # Squishling::Image or Document), path ("arguments.pages[1]"), and reject (call it with a message to refuse the
    # call, listing every problem at once). The return value always replaces the node, so return value to keep it. A
    # rejected call raises InputRejectedError, and runs neither the model nor squish_fallback. The hardened path,
    # squish_when, and squish_fallback still get the input as it was passed. The sanitizers of the configuration,
    # each class in the chain, and the method all run, in that order: none can switch another off.
    #   squish_sanitize do |value:, **|
    #     value.is_a?(String) ? value.gsub(/\b\d{3}-\d{2}-\d{4}\b/, "[SSN]") : value
    #   end
    def squish_sanitize(hook = nil, &block)
      hook = block if hook.nil?
      raise ConfigurationError, "#{self} squish_sanitize needs a block or a callable" if hook.nil?

      (@squishling_sanitizers ||= []) << Sanitizer.validate(hook, to_s)
      self
    end

    # The class chain's sanitizers, a superclass's first.
    def squishling_sanitizers
      squishling_inherited(:squishling_sanitizers, []) + (@squishling_sanitizers || [])
    end

    # Instance state (attributes or instance variables) to send to the LLM alongside the arguments.
    def squish_context(*names)
      (@squishling_context_names ||= []).concat(names.map(&:to_sym))
    end

    def squishling_context_names
      (squishling_inherited(:squishling_context_names, []) + (@squishling_context_names || [])).uniq
    end

    # Make methods elastic. Each may override the class-level settings:
    #   squish :triage, purpose: "...", escalation: %w[claude-haiku-4-5 claude-sonnet-5-5], when: ->(**) { true },
    #                   code_fence: true,
    #                   fallback: ->(error, **) { { priority: "medium" } }, append_to_purpose: [...],
    #                   validate: ->(result, **) { "team is required" if result.team.empty? },
    #                   sanitize: ->(value:, **) { value.is_a?(String) ? value.strip : value },
    #                   harness: :squishsum, max_total_output_tokens: 25_000,
    #                   squawk: ->(output:, error:, **) { Tracer.record(output, error) },
    #                   squawk_on: :retries, apprentice_mode: { report: ->(match:, **) { ... } }, call_id: :ticket_id do
    #     string :priority
    #   end
    def squish(*names, purpose: nil, append_to_purpose: nil, output_schema: nil, model: nil, escalation: nil,
      provider: nil, params: nil, cache: nil, code_fence: nil, harness: nil, when: nil, fallback: nil, validate: nil,
      sanitize: nil, squawk: nil, squawk_on: nil, max_total_output_tokens: nil, max_total_input_tokens: nil,
      apprentice_mode: nil, call_id: nil, &schema_block)
      schema = schema_block ? FieldValidation.create(&schema_block) : output_schema
      model = ModelPath.declare(model, escalation, "#{self} squish")
      raise ConfigurationError, "#{self} squish: provider: needs a model: or escalation:" if provider && !model

      params &&= Params.normalize(params, "#{self} squish params")
      cache = Cache.normalize(cache, "#{self} squish cache")
      harness = Harness.normalize(harness, "#{self} squish") unless harness.nil?
      unless append_to_purpose.nil?
        append_to_purpose = Appendices.normalize(append_to_purpose, "#{self} squish append_to_purpose")
      end
      sanitize = Sanitizer.validate(sanitize, "#{self} squish")
      squawk = Squawk.validate(squawk, "#{self} squish")
      squawk_on = Squawk.validate_on(squawk_on, "#{self} squish")
      budget = Budget.build("#{self} squish", output: max_total_output_tokens, input: max_total_input_tokens)
      apprentice = Apprentice.normalize(apprentice_mode, "#{self} squish")
      call_id = CallId.normalize_source(call_id, "#{self} squish")
      guards = Guards.normalize(binding.local_variable_get(:when), "#{self} squish when:")
      options = { purpose:, append_to_purpose:, output_schema: schema, model:, provider:, params:, cache:,
                  code_fence: CodeFence.normalize(code_fence, "#{self} squish"), harness:, guards:, fallback:,
                  validator: validate, squawk:, squawk_on:, budget:, apprentice:, call_id: }.compact

      names.map(&:to_sym).each do |name|
        (@squishling_methods ||= {})[name] = options
        # Kept apart from the rest of the declaration, which a redeclaration (here or in a subclass) replaces: a
        # sanitizer must keep running, so each declaration's adds to the ones before it.
        ((@squishling_method_sanitizers ||= {})[name] ||= []) << sanitize if sanitize
        @squishling_wrapper.wrap(name)
      end
    end

    # Hand a call to the LLM when a squished method's implementation raises one of the errors, as if its body ended in
    #   rescue ParseError => e
    #     squish!(append_to_purpose: "...", context: { error: e })
    # The error is sent as context under the as: name. The other options are those of `squish!`. A class can declare
    # it more than once; the first match is used, and a subclass's declarations are tried before its parent's:
    #   squish_rescue VendorFormats::ParseError, append_to_purpose: "The parser failed; the error is in the context."
    def squish_rescue(*errors, as: :error, **overrides)
      (@squishling_rescues ||= []) << Rescue.build(self, errors, as:, overrides:)
      self
    end

    def squishling_rescues
      (@squishling_rescues || []) + squishling_inherited(:squishling_rescues, [])
    end

    def squished_methods
      squishling_inherited(:squished_methods, { DEFAULT_METHOD => {} }).merge(@squishling_methods || {})
    end

    def squishling_definition(name)
      options = squished_methods.fetch(name.to_sym) { raise Error, "#{self}##{name} is not squished" }
      Definition.new(klass: self, name: name.to_sym, **options, sanitizer: squishling_method_sanitizers(name.to_sym))
    end

    # The method-level sanitizers of every declaration of the method along the class chain, a superclass's first.
    def squishling_method_sanitizers(name)
      inherited = []
      inherited = superclass.squishling_method_sanitizers(name) if superclass.respond_to?(:squishling_method_sanitizers)
      inherited + (@squishling_method_sanitizers&.fetch(name, nil) || [])
    end

    # Service-object shortcut: InvoiceParser.call(...) == InvoiceParser.new.call(...)
    def call(...)
      new.call(...)
    end

    def inherited(subclass)
      super
      subclass.send(:squishling_install_wrapper)
    end

    private

    # nil leaves a level unset (so the parent's applies); false for cache: is stored, to opt the class out.
    def declare_generation(params, cache, harness)
      @squishling_params = Params.normalize(params, "#{self} params") if params
      @squishling_cache = Cache.normalize(cache, "#{self} cache") unless cache.nil?
      @squishling_harness = Harness.normalize(harness, to_s) unless harness.nil?
    end

    # nil leaves a level unset (so the parent's applies); false for squawk: is stored, to silence it.
    def declare_squawk(squawk, squawk_on)
      @squishling_squawk = Squawk.validate(squawk, to_s) unless squawk.nil?
      @squishling_squawk_on = Squawk.validate_on(squawk_on, "#{self} squishling") unless squawk_on.nil?
    end

    # nil leaves the level unset (so the parent's applies); false is stored, to turn an inherited one off.
    def declare_apprentice(apprentice)
      @squishling_apprentice = Apprentice.normalize(apprentice, to_s) unless apprentice.nil?
    end

    # nil leaves the level unset (so the parent's applies); false is stored, to turn an inherited one off.
    def declare_call_id(call_id)
      @squishling_call_id = CallId.normalize_source(call_id, to_s) unless call_id.nil?
    end

    # Adds the class's own token limits to those it declared before.
    def declare_budget(output, input)
      @squishling_budget = (@squishling_budget || {}).merge(Budget.build(to_s, output:, input:)).freeze
    end

    # Each class gets its own prepended wrapper so overrides in subclasses are routed too.
    def squishling_install_wrapper
      ClassRegistry.register(self)
      @squishling_wrapper = Wrapper.new
      prepend(@squishling_wrapper)

      squished_methods.each_key { |name| @squishling_wrapper.wrap(name) }
    end

    # The superclass's merged setting, or the default at the top of the chain.
    def squishling_inherited(reader, default)
      superclass.respond_to?(reader) ? superclass.public_send(reader) : default
    end

    def squishling_lookup(ivar)
      klass = self
      while klass.is_a?(ClassMethods)
        return klass.instance_variable_get(ivar) if klass.instance_variable_defined?(ivar)

        klass = klass.superclass
      end
      nil
    end
  end
end
