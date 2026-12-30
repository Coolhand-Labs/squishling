# frozen_string_literal: true

module Squishling
  # Checks squished classes without making a request: what can only otherwise fail on a method's first call (its
  # output schema and typed result, its callables' keywords) and the settings the layers resolve to. Collects every
  # problem rather than stopping at the first. See Squishling.verify.
  class Verifier
    # Checks one squished method's Definition. Each check returns messages, or raises what the call would.
    class MethodCheck
      # What a squish_rescue can override (escalation steps and their include_when: procs, params, adapters, harness):
      # checked on the method, and again on each rescue's derived definition.
      OVERRIDABLE = %i[declarations adapters harness step_callables].freeze
      # What the method owns and Definition#for_call carries over unchanged (the schema, squish_when, apprentice, and
      # call_id): checked once. A new check goes in whichever list matches who owns what it checks, and a check meant
      # for rescues too must be in OVERRIDABLE, since a rescue only re-runs that list.
      OWNED = %i[schema method_callables apprentice call_id].freeze
      CHECKS = (OVERRIDABLE + OWNED).freeze

      def initialize(definition, checks: CHECKS, label: definition.label)
        @definition = definition
        @checks = checks
        @label = label
      end

      def problems
        @checks.flat_map { |check| run(check) }
      end

      private

      def run(check)
        Array(send(check)).map { |message| problem(message) }
      rescue ConfigurationError, ArgumentError => e
        [problem(e.message)]
      end

      def problem(message)
        Verification::Problem.new(label: @label, message:)
      end

      # The output schema, its typed result (the Data class a call returns), and the JSON Schema itself.
      def schema
        schema = @definition.schema
        messages = []
        messages << "has no output_schema" unless schema
        messages << "has no purpose" unless @definition.purpose_declared?
        return messages unless schema

        schema.result_class
        metaschema = JSONSchemer.schema(schema.json_schema, regexp_resolver: Schema::REGEXP_RESOLVER)
        messages + metaschema.validate_schema.map { |error| error["error"] } + field_rule_messages(schema)
      end

      # Each field's validate: rule must be callable, take the value, and take the method's inputs as keywords.
      def field_rule_messages(schema)
        names, open = @definition.input_names
        schema.field_validators.filter_map do |field, rule|
          problem = rule_problem(rule, names, open)
          "validate: rule of #{field} #{problem}" if problem
        end
      end

      def rule_problem(rule, names, open)
        return "must respond to call, got #{rule.inspect}" unless rule.respond_to?(:call)
        return unless rule.is_a?(Proc)

        KeywordCheck.value_messages(rule, names, open).first
      end

      # The escalation, generation params, and squawk this method resolves to across method, class, and config.
      def declarations
        steps = @definition.declared_path.first.reject { |step| step[:model].nil? }
        ModelPath.from_escalation(steps, "#{@definition.label} escalation") if steps.any?
        Params.normalize(@definition.params, "#{@definition.label} params")
        Squawk.validate(@definition.squawk, @definition.label)
        @definition.sanitizers.each { |hook| Sanitizer.validate(hook, @definition.label) }
        []
      end

      # The adapter of every escalation step and of the judge must be configured. The default one (a step or judge that
      # names none) is checked here only when named adapters exist, since otherwise the whole run reports it once.
      def adapters
        names = @definition.declared_path.first.map { |step| step[:adapter] }
        judge = @definition.harness.options[:judge]
        names << judge[:adapter] if judge.is_a?(Hash)
        names = names.compact if Verifier.default_adapter_checked_once?
        names.uniq.filter_map { |name| adapter_problem(name) }
      end

      # A message when the step's adapter (nil, the default one) can't be used. Not through Testing's override.
      def adapter_problem(name)
        name.nil? ? Squishling.config.resolved_adapter : Squishling.config.named_adapter(name)
        nil
      rescue ConfigurationError => e
        "adapter: #{e.message}"
      end

      def harness
        harness = @definition.harness
        messages = []
        unless Harness::Registry.fetch(harness.type).equal?(harness.klass)
          messages << "harness #{harness.type.inspect} was unregistered or replaced after it was declared"
        end
        messages << "the judge needs an adapter that supports judgments" if unsupported_judgment?(harness)
        messages
      end

      def unsupported_judgment?(harness)
        judge = harness.options[:judge]
        judge.is_a?(Hash) && judge[:type] == :judgment && !Squishling.config.adapter_for(judge[:adapter]).judgments?
      rescue ConfigurationError
        false # no usable adapter: reported once, as the adapter's own problem
      end

      # The method's own callables that get its inputs as keywords: its guards (squish_when) and the apprentice's when:.
      def method_callables
        gates = []
        gates << [shadowed_apprentice[:when], "apprentice_mode when:"] if shadowed_apprentice&.dig(:when)
        guard_messages + callable_messages(gates)
      end

      # The guards: a Proc or other callable must accept the inputs as keywords; a built-in must read an input the
      # method has. Nothing is called.
      def guard_messages
        guards = @definition.guards
        guards.each_with_index.flat_map { |guard, index| one_guard_messages(guard, guards.one? ? nil : index + 1) }
      end

      def one_guard_messages(guard, position)
        return guard.problems(*@definition.input_names) if guard.is_a?(Guards::Base)

        callable_messages([[Guards.keyword_proc(guard), ["squish_when", *("guard #{position}" if position)].join(" ")]])
      end

      # The include_when: of each escalation step, which a squish_rescue may replace along with the escalation.
      def step_callables
        callable_messages(step_gates)
      end

      def step_gates
        @definition.declared_path.first.filter_map do |step|
          [step[:include_when], "escalation step #{step[:model].inspect} include_when:"] if step[:include_when]
        end
      end

      def callable_messages(gates)
        names, open = @definition.input_names
        gates.flat_map { |callable, what| KeywordCheck.messages(callable, names, open).map { "#{what} #{_1}" } }
      end

      # Apprentice mode shadows the implementation, so a method that declares it needs one. compare: gets the two
      # results, then the inputs as keywords.
      def apprentice
        settings = shadowed_apprentice
        return [] unless settings

        compare = settings[:compare]
        messages = compare ? KeywordCheck.compare_messages(compare, *@definition.input_names) : []
        messages += KeywordCheck.key_messages(settings[:key]) if settings[:key]
        return messages if @definition.implemented?

        ["apprentice_mode: has no Ruby implementation to run alongside the LLM", *messages]
      end

      # The apprentice settings of a method that can be shadowed, or nil. Declared on a class, they apply only to the
      # methods with an implementation, so an LLM-only method isn't checked against them; declared on a method,
      # they always apply (and the method must have one).
      def shadowed_apprentice
        settings = @definition.apprentice
        settings if settings && (@definition.apprentice_declared? || @definition.implemented?)
      end

      # A call_id: that names an input the method has, or a Proc that accepts the inputs as keywords.
      def call_id
        source = @definition.call_id_source
        return [] unless source

        names, open = @definition.input_names
        if source.is_a?(Symbol)
          return [] if open || names.include?(source)

          return ["call_id: names #{source.inspect}, which is not an input of the method (inputs: #{names.join(', ')})"]
        end

        KeywordCheck.messages(source, names, open).map { |message| "call_id: #{message}" }
      end
    end

    # Whether a Proc called as instance_exec(**inputs, &proc) accepts the inputs.
    module KeywordCheck
      POSITIONAL_SLOTS = %i[req opt].freeze

      module_function

      # Messages for how the proc can't be called with the inputs. open: any keyword may be an input (the method
      # takes **), so none can be known.
      def messages(callable, inputs, open)
        return ["must be a Proc, got #{callable.inspect}"] unless callable.is_a?(Proc)
        return [] if open

        parameters = callable.parameters
        [missing_keywords(parameters, inputs), unaccepted_keywords(callable, parameters, inputs),
         missing_positionals(callable, parameters, inputs)].compact
      end

      def missing_keywords(parameters, inputs)
        missing = required_keywords(parameters) - inputs
        return if missing.empty?

        "requires #{keywords(missing)}, which #{missing.one? ? 'is not an input' : 'are not inputs'} of the method"
      end

      # A lambda with no positional parameters, or a proc that names keywords, raises on a keyword it doesn't take.
      # Other procs and positional lambdas receive the keywords as a Hash, or ignore them.
      def unaccepted_keywords(callable, parameters, inputs)
        types = parameters.map(&:first)
        return if types.include?(:keyrest) || !strict?(callable, types)

        unaccepted = inputs - parameters.filter_map { |type, name| name if Squawk::KEYWORD_TYPES.include?(type) }
        return if unaccepted.empty?

        "doesn't accept #{keywords(unaccepted)}, which the method takes as input when a caller passes it (add **)"
      end

      # A lambda's required positional parameters get the keywords as one Hash, or nothing when there are none or
      # the lambda names keywords itself.
      def missing_positionals(callable, parameters, inputs)
        return unless callable.lambda?

        types = parameters.map(&:first)
        required = types.count(:req)
        given = types.intersect?(%i[key keyreq keyrest]) || inputs.empty? ? 0 : 1
        return unless required > given

        "takes #{required} positional argument(s), but is called with keywords only"
      end

      # A lambda rule is called with the value first, so it needs a positional slot for it.
      def missing_value_slot(callable, parameters, noun:)
        return unless callable.lambda? && !positional_slot?(parameters.map(&:first))

        "doesn't take the #{noun} as a positional argument"
      end

      # Whether a callable with no keyword parameter of its own gets a second positional slot for free: with none
      # declared, Ruby converts a non-empty trailing **inputs into a positional Hash to fill the next unfilled req
      # or opt slot. Moot when the inputs will truly be empty (known, not open): then there's nothing to convert.
      def hash_fills_a_slot?(types, inputs, open)
        !types.intersect?(Squawk::KEYWORD_TYPES) && !types.include?(:keyrest) && (open || inputs.any?)
      end

      # Only the value is ever given directly; a second required slot is filled by the inputs, converted to a
      # Hash, only when the callable declares no keywords and the inputs won't be empty — a third has nothing left
      # to fill it either way.
      def excess_value_positionals(callable, parameters, inputs, open, noun:)
        return unless callable.lambda?

        types = parameters.map(&:first)
        slots = 1 + (hash_fills_a_slot?(types, inputs, open) ? 1 : 0)
        return if types.count(:req) <= slots

        "takes more than one required positional argument, but is called with only the #{noun}"
      end

      # A lambda with the value's one required slot filled still needs a keyword parameter (so the inputs land
      # there), a rest positional (which absorbs anything), or a second req/opt positional (which catches the
      # inputs as a trailing Hash, Ruby's fallback when a callable declares no keywords at all): with none of those,
      # any inputs at all raise ArgumentError, not just an unknown one. Moot when the method truly takes none (open:
      # it might, so still checked then).
      def missing_keyword_slot(callable, parameters, inputs, open)
        return unless callable.lambda? && (open || inputs.any?)

        types = parameters.map(&:first)
        return if types.include?(:rest) || types.include?(:keyrest) || types.intersect?(Squawk::KEYWORD_TYPES)

        positional = %i[req opt]
        return if types.count { |type| positional.include?(type) } > 1

        "doesn't accept the method's inputs as keywords (add **)"
      end

      # Messages for a Proc called as instance_exec(value, **inputs, &callable): a positional slot for the value,
      # then the inputs as keywords (none, when open). Shared by a field's validate: rule (noun: "field's value",
      # the default) and a challenger's arguments: transform (see Experiment.argument_problems, noun: "argument's
      # value"), both called this way.
      def value_messages(callable, inputs, open, noun: "field's value")
        parameters = callable.parameters
        message = missing_value_slot(callable, parameters, noun:) ||
                  excess_value_positionals(callable, parameters, inputs, open, noun:) ||
                  missing_keyword_slot(callable, parameters, inputs, open) ||
                  value_keyword_problem(callable, parameters, inputs, open)
        message ? [message] : []
      end

      # unaccepted_keywords still runs when open: the names it's given are the ones known for certain (an
      # implemented method's own declared keywords, even one that also takes **rest), so a callable that doesn't
      # accept one of them is still wrong, whatever else **rest might carry. missing_keywords doesn't: a missing
      # one might still arrive through **rest, so open leaves it unchecked.
      def value_keyword_problem(callable, parameters, inputs, open)
        return unaccepted_keywords(callable, parameters, inputs) if open

        missing_keywords(parameters, inputs) || unaccepted_keywords(callable, parameters, inputs)
      end

      # Whether parameters of these types can take a value positionally.
      def positional_slot?(types) = types.intersect?(%i[req opt rest])

      def required_keywords(parameters) = parameters.filter_map { |type, name| name if type == :keyreq }

      # For an apprentice's key:, a Proc called as instance_exec(result, &proc): a lambda needs one positional slot for
      # the result and no more required, and nothing may require a keyword.
      def key_messages(callable)
        parameters = callable.parameters
        required = required_keywords(parameters)
        messages = callable.lambda? ? key_positionals(parameters.map(&:first)) : []
        messages << "requires #{keywords(required)}, but is called with the result alone" if required.any?
        messages.map { |message| "apprentice_mode key: #{message}" }
      end

      def key_positionals(types)
        required = types.count(:req)
        return ["takes #{required} positional arguments, but is called with the result alone"] if required > 1

        positional_slot?(types) ? [] : ["doesn't take the result as a positional argument"]
      end

      # For an apprentice's compare:, a Proc called as instance_exec(ruby, llm, **inputs, &proc).
      def compare_messages(callable, inputs, open)
        parameters = callable.parameters
        messages = compare_positionals(callable, parameters.map(&:first), inputs, open)
        unless open
          messages += [missing_keywords(parameters, inputs), unaccepted_keywords(callable, parameters, inputs)].compact
        end
        messages.map { |message| "apprentice_mode compare: #{message}" }
      end

      # A compare: takes the two results positionally, then the inputs as keywords. A proc, or a lambda that names no
      # keywords, gets the inputs (when the method has some) as one more positional Hash.
      def compare_positionals(callable, types, inputs, open)
        named = types.intersect?(%i[key keyreq keyrest])
        hash = named || open || inputs.empty? ? 0 : 1
        required = types.count(:req)
        if required > 2 + hash
          called = hash == 1 ? "two results and the inputs" : "two results"
          return ["takes #{required} positional arguments, but is called with #{called}"]
        end

        callable.lambda? ? compare_slots(types, named, open || inputs.any?) : []
      end

      # A lambda must take both results, and the inputs either as keywords or (naming none) as a Hash.
      def compare_slots(types, named, keywords)
        slots = types.include?(:rest) ? 3 : types.count { |type| POSITIONAL_SLOTS.include?(type) }
        return ["doesn't take the two results (the Ruby result and the LLM's) as positional arguments"] if slots < 2
        return ["doesn't take the method's inputs as keywords (add **)"] if keywords && !named && slots < 3

        []
      end

      def strict?(callable, types)
        keywords = types.intersect?(Squawk::KEYWORD_TYPES)
        callable.lambda? ? keywords || !types.intersect?(%i[req opt rest]) : keywords
      end

      def keywords(names)
        names.map { |name| "#{name}:" }.join(", ")
      end
    end

    # Whether the default adapter (what a step or judge that names none uses) is checked once for the whole run, not
    # per method: unless named adapters are configured, and always when SQUISHLING_ADAPTER replaces it for every step.
    def self.default_adapter_checked_once?
      Adapter::Override.requested ? true : !Squishling.config.adapters.any?
    end

    def initialize(classes)
      classes.each { |klass| check_squished!(klass) }
      @classes = classes
    end

    def call
      Verification::Report.new(adapter_problems + @classes.flat_map { |klass| class_problems(klass) },
        warnings: @classes.flat_map { |klass| ExperimentCheck.new(klass).warnings })
    end

    private

    def check_squished!(klass)
      return if klass.is_a?(Class) && klass.include?(Squishling)

      raise ConfigurationError, "#{klass.inspect} doesn't include Squishling"
    end

    # The adapter that resolves, with SQUISHLING_ADAPTER, the candidates of config.adapter (at least one registered,
    # with its gem, and #available?), or RubyLLM's, must be usable, unless named adapters are configured and no
    # variable is set: then the default one is only needed by the steps that use it, which each method's check
    # reports. The named adapters are built when assigned. Resolving builds adapters and asks #available?; it never
    # makes a request.
    def adapter_problems
      Squishling.config.resolved_adapter if self.class.default_adapter_checked_once?
      []
    rescue ConfigurationError => e
      [Verification::Problem.new(label: "adapter", message: e.message)]
    end

    def class_problems(klass)
      methods = klass.squishling_methods_in_use.flat_map do |name|
        definition = klass.squishling_definition(name)
        own = MethodCheck.new(definition).problems
        own + rescue_problems(klass, definition).reject { |found| own.any? { |known| known.message == found.message } }
      end
      methods + ExperimentCheck.new(klass).problems
    end

    def rescue_problems(klass, definition)
      klass.squishling_rescues.flat_map do |declared|
        label = "#{definition.label} squish_rescue"
        derived = definition.for_call(**declared.overrides)
        MethodCheck.new(derived, checks: MethodCheck::OVERRIDABLE, label:).problems
      rescue ConfigurationError, ArgumentError => e
        [Verification::Problem.new(label:, message: e.message)]
      end
    end
  end
end
