# frozen_string_literal: true

require "date"
require "digest"
require "time"

module Squishling
  # A champion/challenger test of one squished method (see ClassMethods#squish_experiment and docs/experiments.md): the
  # method as declared (the champion) against one challenger that changes one thing, each call served by one of them.
  # Squishling assigns each call to an arm, tags what it reports with the arm, and runs the test until its end date;
  # the outer-loop agent judges it (see OuterLoopAgent.exposure). Frozen once declared.
  class Experiment
    # What a challenger may change that squish! could (see Definition#for_call), plus adapter: (with model:).
    SETTINGS = %i[model escalation provider adapter params harness purpose append_to_purpose cache
                  max_total_output_tokens max_total_input_tokens].freeze
    # The method's contract, which both arms share: a challenger can't change it.
    CONTRACT = %i[output_schema schema validate fallback sanitize when squish_when squawk squawk_on apprentice_mode
                  call_id].freeze
    NAME = /\A[A-Za-z_][A-Za-z0-9_]*\z/
    # What Coolhand accepts as an experiment key ("Class#method/name"): a letter or digit first, then letters, digits,
    # and _.:#/?!-, at most MAX_KEY_LENGTH characters. An operator method (`+`, `[]`) can't be in one.
    KEY = %r{\A[A-Za-z0-9][A-Za-z0-9_.:#/?!-]*\z}
    MAX_KEY_LENGTH = 255
    # A challenger's squish: when it declares none (the champion's squish_when decides).
    UNSET = Object.new.tap { |unset| def unset.inspect = "UNSET" }.freeze

    # What the experiment believes: the sentence, and the signals the challenger lowers, raises, and holds (doesn't
    # make worse), as Symbols.
    Hypothesis = Data.define(:text, :lowers, :raises, :holds) do
      def to_h = { text:, lowers:, raises:, holds: }
    end

    # The one challenger: its share of the units (traffic_percent), the squish! settings it changes, how it routes
    # (squish: true, false, a Proc, or UNSET), the method it runs instead (implementation), the errors of your own that
    # send its call back to the champion (revert_on), and the fields it redeclares (schema_override: a schema class of
    # those fields, same names and types as the champion's, other rules; or nil).
    Challenger = Data.define(:traffic_percent, :settings, :squish, :implementation, :revert_on, :schema_override) do
      # Whether it changes what the model is sent or held to (a setting or a field's rules), as opposed to only which
      # code runs.
      def settings_changed? = settings.any? || !schema_override.nil?

      # The settings as Definition#for_call takes them: model: with adapter: becomes a one-step escalation.
      def definition_settings
        adapter = settings[:adapter]
        return settings unless adapter

        step = { model: settings[:model], provider: settings[:provider], adapter: }.compact
        settings.except(:model, :provider, :adapter).merge(escalation: [step])
      end

      # What it changed, as declared (traffic_percent aside).
      def changes
        code = { squish: (squish unless squish.equal?(UNSET)), implementation: }.compact
        code[:revert_on] = revert_on if revert_on.any?
        code[:output_schema_override] = Experiment.schema_summary(schema_override) if schema_override
        settings.merge(code)
      end
    end

    FORCED = :__squishling_forced_arms__
    private_constant :FORCED

    class << self
      # Builds an experiment from a squish_experiment block. Raises ConfigurationError for any mistake in it.
      def declare(owner, name, on, &block)
        where = "#{owner} squish_experiment #{name.inspect}"
        raise ConfigurationError, "#{where} needs a block" unless block

        builder = Builder.new(where)
        builder.instance_eval(&block)
        builder.build(owner:, name: check_name(name, where), target: check_on(on, where))
      end

      # Runs the block with every call of the class's (and its subclasses') experiment on the given arm, whatever its
      # window, traffic_percent, or config.experiments_enabled say. For tests (see Testing.with_challenger); not public
      # API. Fiber-local.
      def forcing(klass, name, arm) # :nodoc:
        stack = (Thread.current[FORCED] ||= [])
        stack.push([klass, name.to_sym, arm])
        yield
      ensure
        stack&.pop
      end

      # The arm a forcing block puts the experiment's calls on, or nil.
      def forced_arm(klass, name)
        Thread.current[FORCED]&.reverse_each&.find { |owner, forced, _| forced == name && klass <= owner }&.last
      end

      # The fields a challenger's output_schema_override redeclares, as plain data: their JSON Schema, and their
      # validate: rules (by where they are defined).
      def schema_summary(override)
        rules = override.respond_to?(:squishling_field_validators) ? override.squishling_field_validators : {}
        { fields: Schema.for(override).json_schema.fetch("properties", {}), validate: rules }
      end

      # A value as plain JSON data, for a fingerprint or a description of the challenger: a Proc by where it is defined
      # (its behavior can't be compared), a class or module by its name.
      def plain(value)
        case value
        when Hash then value.to_h { |key, item| [key.to_s, plain(item)] }
        when Array then value.map { |item| plain(item) }
        when Proc then { "rule" => value.source_location&.join(":") }
        when Module then value.name || value.inspect
        when Symbol then value.to_s
        when String, Numeric, true, false, nil then value
        else value.class.name
        end
      end

      # A window bound as a Time: a String is read in Time.zone under Rails, otherwise in UTC unless it names an
      # offset.
      def time(value, where)
        case value
        when Time then value
        when DateTime then value.to_time
        when Date then date_time(value)
        when String then parse_time(value, where)
        else raise ConfigurationError, "#{where} must be a Time, a Date, or a date String, got #{value.class}"
        end
      end

      private

      def check_name(name, where)
        return name.to_sym if (name.is_a?(Symbol) || name.is_a?(String)) && name.to_s.match?(NAME)

        raise ConfigurationError, "#{where}: the name must be a Symbol of letters, digits, and underscores"
      end

      def check_on(on, where)
        return on if on.nil?
        return on.to_sym if on.is_a?(Symbol) || on.is_a?(String)

        raise ConfigurationError, "#{where} on: must name a squished method, got #{on.inspect}"
      end

      def zone
        Time.zone if Time.respond_to?(:zone)
      end

      # The start of a Date: in Time.zone under Rails, else in UTC.
      def date_time(date)
        fields = [date.year, date.month, date.day]
        zone ? zone.local(*fields) : Time.utc(*fields)
      end

      def parse_time(text, where)
        zone ? zone.parse(text) || raise(ArgumentError) : parsed_time(Date._parse(text))
      rescue ArgumentError, RangeError
        raise ConfigurationError, "#{where} must be a date or time, got #{text.inspect}"
      end

      # A time from Date._parse's parts: in UTC unless they name an offset.
      def parsed_time(parts)
        raise ArgumentError unless parts[:year] && parts[:mon] && parts[:mday]

        fields = [*parts.values_at(:year, :mon, :mday), *parts.values_at(:hour, :min, :sec).map(&:to_i)]
        parts[:offset] ? Time.new(*fields, parts[:offset]) : Time.utc(*fields)
      end
    end

    attr_reader :owner, :name, :target, :hypothesis, :starts_at, :ends_at, :squawk_on_end, :split, :challenger,
      :fingerprint

    def initialize(owner:, name:, target:, hypothesis:, starts_at:, ends_at:, squawk_on_end:, split:, challenger:)
      @owner = owner
      @name = name
      @target = target
      @hypothesis = hypothesis
      @starts_at = starts_at
      @ends_at = ends_at
      @squawk_on_end = squawk_on_end
      @split = split
      @challenger = challenger
      method = target || owner.squishling_experiment_target
      check_challenger(method)
      check_key(method)
      @fingerprint = Digest::SHA256.hexdigest(JSON.generate(fingerprint_source))[0, 12]
      freeze
    end

    # The experiment's name as the outer-loop agent knows it: "Class#method/name". Unique per squished method.
    def key(label) = "#{label}/#{name}"

    # Why the key of the method labelled label can't be sent to Coolhand, or nil.
    def key_problem(label)
      key = key(label)
      return if key.length <= MAX_KEY_LENGTH && key.match?(KEY)

      "its key #{key.inspect} can't be sent to Coolhand: a key starts with a letter or digit, has only letters, " \
        "digits, and _.:#/?!-, and is at most #{MAX_KEY_LENGTH} characters (rename the experiment, or test another " \
        "method)"
    end

    # Whether the experiment assigns calls now: experiments are enabled, and the window is open. The first call after
    # the window closed is told to Notices (logged, and reported once per process).
    def live?(definition, now = Time.now)
      return false unless Squishling.config.experiments_enabled
      return false if starts_at && now < starts_at
      return true if now < ends_at

      Notices.ended(self, definition)
      false
    end

    def ended?(now = Time.now) = now >= ends_at

    # The value a call is assigned by under split_by, as a String, or nil when the input or rule gives nil (without
    # split_by, each call is its own unit: see Trial). Raises ConfigurationError for a value that can't be read the
    # same way in every process.
    def unit_for(receiver, inputs, label)
      value = split.is_a?(Symbol) ? inputs[split] : receiver.instance_exec(**inputs, &split)
      return if value.nil?
      return value.to_s if value.is_a?(String) || value.is_a?(Symbol) || value.is_a?(Integer)

      raise ConfigurationError, "#{key(label)}: split_by gave a #{value.class}; it must give a String, Symbol, or " \
                                "Integer, the same for every call of one unit"
    end

    # How calls are grouped (never a unit's value): each call, an input, or a rule.
    def unit
      case split
      when nil then { kind: "call" }
      when Symbol then { kind: "input", name: split.to_s }
      else { kind: "rule", name: split.source_location&.join(":") }
      end
    end

    # What the challenger changed, as plain data: the keys, and their values (a Proc by where it is defined).
    def challenger_summary
      changes = challenger.changes
      { changed: changes.keys.map(&:to_s), settings: self.class.plain(changes) }
    end

    # The fields an Exposure takes from the experiment, for the method labelled label.
    def details(label)
      { experiment: key(label), name:, label:, fingerprint:, hypothesis:, starts_at:, ends_at:,
        traffic_percent: challenger.traffic_percent, unit:, challenger: challenger_summary, squawk_on_end: }
    end

    def inspect = "#<#{self.class} #{owner}/#{name} fingerprint=#{fingerprint}>"
    alias_method :to_s, :inspect

    private

    # Checks the challenger's settings exactly as squish! would, and its redeclared fields against the schema of the
    # method it tests when that is known and declared already (verify checks it otherwise), so a mistake fails here,
    # not on a call.
    def check_challenger(method)
      declared = method && owner.squished_methods.key?(method)
      base = declared ? owner.squishling_definition(method) : Definition.new(klass: owner, name: method || :call)
      challenger = base.for_challenger(nil, self)
      challenger.call_schema if declared && challenger.schema
    end

    # Refuses a key Coolhand can't take, when the class has a name and the method is known (verify checks the rest:
    # an anonymous class, a subclass, a method named later).
    def check_key(method)
      named = !Module.instance_method(:name).bind_call(owner).nil? # not the class's own `name`, which it may override
      problem = named && method && key_problem("#{owner}##{method}")
      raise ConfigurationError, "#{owner} squish_experiment #{name.inspect}: #{problem}" if problem
    end

    # What makes a different treatment: the challenger's changes and how calls are split, never its traffic_percent
    # (a ramp is the same treatment on more units) or the hypothesis.
    def fingerprint_source
      self.class.plain({ challenger: challenger.changes, split: unit })
    end

    # The squish_experiment block (instance_eval'd): hypothesis, runs, split, and one challenger.
    class Builder
      def initialize(where)
        @where = where
      end

      # The sentence you would write in the PR, and the signals the challenger lowers, raises, and holds.
      def hypothesis(text = nil, lowers: nil, raises: nil, holds: nil)
        once!(:@hypothesis, "hypothesis")
        unless text.is_a?(String) && !text.strip.empty?
          raise ConfigurationError, "#{@where} hypothesis needs its text: the sentence you would write in the PR"
        end

        signals = { lowers:, raises:, holds: }.transform_values { |value| signal_list(value) }
        if signals.values.all?(&:empty?)
          raise ConfigurationError,
            "#{@where} hypothesis needs lowers:, raises:, or holds:"
        end

        repeated = signals.values.flatten.tally.select { |_, count| count > 1 }.keys
        refuse!(repeated, "hypothesis names", " in more than one of lowers:, raises:, and holds:")

        @hypothesis = Hypothesis.new(text: text.strip.freeze, **signals)
      end

      # The window: ends_at: (required) and starts_at:, each a Time, a Date, or a date String. squawk_on_end: sends
      # one report per process once the window has closed.
      def window(ends_at: nil, starts_at: nil, squawk_on_end: false)
        once!(:@ends_at, "window")
        raise ConfigurationError, "#{@where} window needs ends_at:, when the experiment ends" if ends_at.nil?
        unless [true, false].include?(squawk_on_end)
          raise ConfigurationError, "#{@where} window squawk_on_end: must be true or false"
        end

        @starts_at = starts_at && Experiment.time(starts_at, "#{@where} window starts_at:")
        @ends_at = Experiment.time(ends_at, "#{@where} window ends_at:")
        @squawk_on_end = squawk_on_end
        return unless @starts_at && @ends_at <= @starts_at

        raise ConfigurationError, "#{@where} window ends_at: must be after starts_at:"
      end

      # The unit of assignment: an input's name, or a Proc given the inputs (instance_exec'd on the instance).
      def split_by(unit = nil, &block)
        once!(:@split, "split_by")
        unit ||= block
        @split = case unit
                 when Symbol, String then unit.to_sym
                 when Proc then unit
                 else raise ConfigurationError, "#{@where} split_by must name an input or be a Proc, got #{unit.class}"
        end
      end

      # The challenger: traffic_percent: (above 0, below 100), and the one thing it changes. The block may hold an
      # output_schema_override.
      def challenger(traffic_percent: nil, squish: UNSET, implementation: nil, revert_on: nil, **settings, &block)
        once!(:@challenger, "challenger")
        check_keys!(settings)
        @challenger = Challenger.new(
          traffic_percent: percent(traffic_percent), settings: settings.freeze, squish: route(squish),
          implementation: implementation_name(implementation), revert_on: errors(revert_on),
          schema_override: block && Overrides.collect(@where, &block)
        )
        return if @challenger.settings_changed? || !@challenger.changes.except(:revert_on).empty?

        raise ConfigurationError, "#{@where} challenger changes nothing; give it the one thing it tests"
      end

      def build(owner:, name:, target:)
        raise ConfigurationError, "#{@where} needs a hypothesis" unless @hypothesis
        raise ConfigurationError, "#{@where} needs a window with ends_at:" unless @ends_at
        raise ConfigurationError, "#{@where} needs a challenger" unless @challenger

        Experiment.new(owner:, name:, target:, hypothesis: @hypothesis, starts_at: @starts_at, ends_at: @ends_at,
          squawk_on_end: @squawk_on_end, split: @split, challenger: @challenger)
      end

      private

      def once!(ivar, what)
        return unless instance_variable_defined?(ivar)

        detail = what == "challenger" ? "; an experiment has one challenger (run the next one after it)" : ""
        raise ConfigurationError, "#{@where} declares #{what} twice#{detail}"
      end

      # Raises ConfigurationError naming the values, unless there are none.
      def refuse!(values, before, after)
        return if values.empty?

        raise ConfigurationError, "#{@where} #{before} #{values.map(&:inspect).join(', ')}#{after}"
      end

      def signal_list(value)
        list = Array(value)
        names = list.map { |signal| signal.is_a?(String) ? signal.to_sym : signal }
        return names.freeze if names.all? { |signal| signal.is_a?(Symbol) && signal.to_s.match?(NAME) }

        raise ConfigurationError, "#{@where} hypothesis signals must be Symbols, got #{value.inspect}"
      end

      def check_keys!(settings)
        refuse!(settings.keys & CONTRACT, "challenger can't change",
          ": it is the method's contract, which both arms share")
        refuse!(settings.keys - SETTINGS, "challenger doesn't take", "")
        if settings[:adapter] && !settings[:model]
          raise ConfigurationError,
            "#{@where} challenger adapter: needs model:"
        end
        return unless settings[:adapter] && settings[:escalation]

        raise ConfigurationError, "#{@where} challenger adapter: goes on each escalation: step instead"
      end

      def percent(value)
        threshold = value.is_a?(Numeric) && value.real? ? (value * 100).round : 0
        return value.to_f if threshold.between?(1, Assignment::BUCKETS - 1)

        raise ConfigurationError, "#{@where} challenger needs traffic_percent: above 0 and below 100, got " \
                                  "#{value.inspect}"
      end

      def route(squish)
        return squish if squish.equal?(UNSET) || [true, false].include?(squish) || squish.is_a?(Proc)

        raise ConfigurationError, "#{@where} challenger squish: must be true, false, or a Proc, got #{squish.inspect}"
      end

      def implementation_name(name)
        return if name.nil?
        return name.to_sym if (name.is_a?(Symbol) || name.is_a?(String)) && !name.to_s.empty?

        raise ConfigurationError,
          "#{@where} challenger implementation: must name an instance method, got #{name.inspect}"
      end

      def errors(classes)
        list = Array(classes)
        unless list.all? { |error| error.is_a?(Class) && error <= StandardError }
          raise ConfigurationError, "#{@where} challenger revert_on: needs exception classes that inherit " \
                                    "StandardError, got #{classes.inspect}"
        end
        if list.any? { |error| error <= Error }
          raise ConfigurationError, "#{@where} challenger revert_on: can't name Squishling's own errors (an " \
                                    "InvalidOutputError or LLMError already reverts; a setup mistake never does)"
        end

        list.freeze
      end
    end

    # A challenger block: output_schema_override, which redeclares some of the method's top-level fields with the
    # schema DSL (output_schema's): the same names and JSON types, other rules (description:, enum:, a format or a
    # range, validate:). Types are checked against the champion's when a call uses the schema (and by verify).
    class Overrides
      def self.collect(where, &)
        overrides = new(where)
        overrides.instance_eval(&)
        overrides.schema or raise ConfigurationError, "#{where} challenger's block needs an output_schema_override"
      end

      attr_reader :schema

      def initialize(where)
        @where = where
        @schema = nil
      end

      def output_schema_override(&block)
        raise ConfigurationError, "#{@where} output_schema_override needs a block of field declarations" unless block
        raise ConfigurationError, "#{@where} declares output_schema_override twice" if @schema

        @schema = FieldValidation.create(&block)
        fields = Schema.for(@schema).json_schema.fetch("properties", {})
        raise ConfigurationError, "#{@where} output_schema_override declares no fields" if fields.empty?
      end
    end
  end
end
