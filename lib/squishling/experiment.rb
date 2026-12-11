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
    # The longest goal: an experiment's or an apprentice's (see .normalize_goal).
    MAX_GOAL_LENGTH = 2_000
    # A challenger's squish: when it declares none (the champion's squish_when decides).
    UNSET = Object.new.tap { |unset| def unset.inspect = "UNSET" }.freeze

    # What the experiment believes: the sentence, and the signals the challenger lowers, raises, and holds (doesn't
    # make worse), as Symbols.
    Hypothesis = Data.define(:text, :lowers, :raises, :holds) do
      def to_h = { text:, lowers:, raises:, holds: }
    end

    # The one challenger: its share of the units (traffic_percent), the squish! settings it changes, how it routes
    # (squish: true, false, a Proc, or UNSET), the method it runs instead (implementation), the errors of your own that
    # send its call back to the champion (revert_on), the fields it redeclares (schema_override: a schema class of
    # those fields, same names and types as the champion's, other rules; or nil), and the named arguments it transforms
    # before the request is built (arguments: a Hash of argument name => Proc).
    Challenger = Data.define(:traffic_percent, :settings, :squish, :implementation, :revert_on, :schema_override,
      :arguments) do
      # Whether it changes what the model is sent or held to (a setting, a field's rules, or an argument's value), as
      # opposed to only which code runs.
      def settings_changed? = settings.any? || !schema_override.nil? || arguments.any?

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
        code[:arguments] = arguments if arguments.any?
        settings.merge(code)
      end
    end

    FORCED = :__squishling_forced_arms__
    private_constant :FORCED

    class << self
      # Builds an experiment from a squish_experiment block. Raises ConfigurationError for any mistake in it.
      def declare(owner, name, on, goal: nil, &block)
        where = "#{owner} squish_experiment #{name.inspect}"
        raise ConfigurationError, "#{where} needs a block" unless block

        goal = normalize_goal(goal, "#{where} goal:")
        builder = Builder.new(where)
        builder.instance_eval(&block)
        builder.build(owner:, name: check_name(name, where), target: check_on(on, where), goal:)
      end

      # A goal: what decision the test informs, and what a mistake costs, in prose, for the outer-loop agent (an
      # experiment's or an apprentice's). nil when none is given; otherwise stripped, as UTF-8, frozen. Raises
      # ConfigurationError, named by what, for anything but non-blank text of at most MAX_GOAL_LENGTH characters.
      # Shared with Apprentice.normalize; not public API.
      def normalize_goal(value, what)
        return if value.nil?
        unless value.is_a?(String)
          raise ConfigurationError, "#{what} must be a String, got #{Appendices.describe(value)}"
        end

        text = utf8(value)&.gsub(/\A[[:space:]]+|[[:space:]]+\z/, "")
        raise ConfigurationError, "#{what} must be valid text" unless text

        raise ConfigurationError, "#{what} is blank; leave it out instead" if text.empty?
        return text.freeze if text.length <= MAX_GOAL_LENGTH

        raise ConfigurationError, "#{what} must be at most #{MAX_GOAL_LENGTH} characters, got #{text.length}"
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

      # A short, stable digest of a treatment (plain data, see .plain): the same settings give the same fingerprint in
      # every process. Used for a challenger and for an apprentice (see Definition#apprentice_tags).
      def fingerprint(source) = Digest::SHA256.hexdigest(JSON.generate(plain(source)))[0, 12]

      # Each problem with a challenger's arguments: against the method it tests: a key naming an argument the method
      # doesn't have, or a transform whose shape doesn't accept the value and the inputs (like a field's validate:
      # rule). Shared by the eager check (Experiment#check_arguments, when the method's inputs are already known)
      # and the deferred one (Verifier::ExperimentCheck#argument_messages, otherwise). The name check is skipped
      # when the method takes ** (open): it could be anything. The shape check always runs: a transform's own
      # callable shape is checked independent of which names exist, since open or not it is still called with the
      # method's actual inputs.
      def argument_problems(definition, arguments)
        return [] if arguments.empty?

        names, open = definition.input_names
        name_messages = open ? [] : unknown_argument_messages(arguments.keys, names)
        name_messages + argument_shape_messages(arguments, names, open)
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

      # A String as valid UTF-8 text, or nil when it isn't valid text: one of another encoding is converted, and
      # binary bytes that are valid UTF-8 are read as it. For a unit and a goal; not public API.
      def utf8(text)
        converted = case text.encoding
                    when Encoding::UTF_8 then text
                    when Encoding::BINARY then text.dup.force_encoding(Encoding::UTF_8)
                    else text.encode(Encoding::UTF_8)
        end
        converted if converted.valid_encoding?
      rescue EncodingError
        nil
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

      def unknown_argument_messages(keys, names)
        unknown = keys - names
        return [] if unknown.empty?

        ["challenger arguments: names #{unknown.map(&:inspect).join(', ')}, which " \
         "#{unknown.one? ? 'is not an input' : 'are not inputs'} of the method (inputs: #{names.join(', ')})"]
      end

      def argument_shape_messages(arguments, names, open)
        arguments.flat_map do |name, transform|
          Verifier::KeywordCheck.value_messages(transform, names, open, noun: "argument's value")
            .map { |message| "challenger arguments: #{name.inspect} #{message}" }
        end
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

    attr_reader :owner, :name, :target, :goal, :hypothesis, :starts_at, :ends_at, :squawk_on_end, :split,
      :challenger, :fingerprint

    def initialize(owner:, name:, target:, hypothesis:, starts_at:, ends_at:, squawk_on_end:, split:, challenger:,
      goal: nil)
      @owner = owner
      @name = name
      @target = target
      @goal = goal
      @hypothesis = hypothesis
      @starts_at = starts_at
      @ends_at = ends_at
      @squawk_on_end = squawk_on_end
      @split = split
      @challenger = challenger
      check_challenger(target || owner.squishling_experiment_target)
      @fingerprint = self.class.fingerprint(fingerprint_source)
      freeze
    end

    # The experiment's name as the outer-loop agent knows it: "Class#method/name". Unique per squished method.
    def key(label) = "#{label}/#{name}"

    # Whether the experiment assigns calls now: experiments are enabled, the window is open, and the outer-loop agent
    # doesn't say it was stopped (see OuterLoopAgent.experiment_running?). The first call after the window closed is
    # told to Notices (logged, and reported once per process); a stop is logged once.
    def live?(definition, now = Time.now)
      return false unless Squishling.config.experiments_enabled
      return false if starts_at && now < starts_at

      unless now < ends_at
        Notices.ended(self, definition)
        return false
      end

      running = OuterLoopAgent.experiment_running?(key(definition.label), fingerprint)
      Notices.stopped(self, definition) unless running
      running
    end

    def ended?(now = Time.now) = now >= ends_at

    # The value a call is assigned by under split_by, as a UTF-8 String, or nil when the input or rule gives nil or a
    # value that can't be read the same way in every process (anything but a String, Symbol, or Integer, or a String
    # that isn't valid text): the call goes to the champion, and one warning per experiment and kind (nil, or not
    # usable) names the value's class, never the value. The unit comes from the caller's input, so a bad one never fails
    # the call. Without split_by, each call is its own unit (see Trial). An error the split_by Proc raises is your own
    # code's and propagates. warn: false (a forced arm, which needs no unit) skips the warning.
    def unit_for(receiver, inputs, label, warn: true)
      value = split.is_a?(Symbol) ? inputs[split] : receiver.instance_exec(**inputs, &split)
      unit = unit_string(value)
      return unit if unit || !warn

      Notices.warn_once(value.nil? ? :unit : :unit_type, key(label),
        "split_by gave #{unit_problem(value)}, so those calls get the champion and aren't reported")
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
      { experiment: key(label), name:, label:, fingerprint:, goal:, hypothesis:, starts_at:, ends_at:,
        traffic_percent: challenger.traffic_percent, unit:, challenger: challenger_summary, squawk_on_end: }
    end

    def inspect = "#<#{self.class} #{owner}/#{name} fingerprint=#{fingerprint}>"
    alias_method :to_s, :inspect

    private

    # What is wrong with a unit, by its class only (never its value).
    def unit_problem(value)
      return "nil" if value.nil?
      return "a #{value.class} that isn't valid text" if value.is_a?(String) || value.is_a?(Symbol)

      "a #{value.class}, which can't be a unit (it must be a String, Symbol, or Integer)"
    end

    # A unit's text as UTF-8 (a String of another encoding is converted, so it hashes as the same text; binary bytes
    # that are valid UTF-8 are read as it, as they always hashed), or nil when it isn't a String, Symbol, or Integer, or
    # is text that doesn't convert.
    def unit_string(value)
      return value.to_s if value.is_a?(Integer)
      return unless value.is_a?(String) || value.is_a?(Symbol)

      Experiment.utf8(value.to_s)
    end

    # Checks the challenger's settings exactly as squish! would, its redeclared fields against the schema of the
    # method it tests, and its arguments: keys and transforms against the method's inputs, all when the method is
    # known and declared already (verify checks them otherwise), so a mistake fails here, not on a call.
    def check_challenger(method)
      declared = method && owner.squished_methods.key?(method)
      base = declared ? owner.squishling_definition(method) : Definition.new(klass: owner, name: method || :call)
      challenger = base.for_challenger(nil, self)
      challenger.call_schema if declared && challenger.schema
      check_arguments(base) if declared
    end

    def check_arguments(definition)
      message = Experiment.argument_problems(definition, @challenger.arguments).first
      raise ConfigurationError, "#{definition.label} #{message}" if message
    end

    # What makes a different treatment: the challenger's changes and how calls are split, never its traffic_percent
    # (a ramp is the same treatment on more units), the hypothesis, or the goal (editing either restates the same test).
    def fingerprint_source = { challenger: challenger.changes, split: unit }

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

      # The challenger: traffic_percent: (above 0, below 100), and the one thing it changes. arguments: transforms a
      # named caller-supplied argument's value, only for calls the challenger actually serves, before the request is
      # built. The block may hold an output_schema_override.
      def challenger(traffic_percent: nil, squish: UNSET, implementation: nil, revert_on: nil, arguments: {},
        **settings, &block)
        once!(:@challenger, "challenger")
        check_keys!(settings)
        @challenger = Challenger.new(
          traffic_percent: percent(traffic_percent), settings: settings.freeze, squish: route(squish),
          implementation: implementation_name(implementation), revert_on: errors(revert_on),
          schema_override: block && Overrides.collect(@where, &block), arguments: argument_transforms(arguments)
        )
        return if @challenger.settings_changed? || !@challenger.changes.except(:revert_on).empty?

        raise ConfigurationError, "#{@where} challenger changes nothing; give it the one thing it tests"
      end

      def build(owner:, name:, target:, goal:)
        raise ConfigurationError, "#{@where} needs a hypothesis" unless @hypothesis
        raise ConfigurationError, "#{@where} needs a window with ends_at:" unless @ends_at
        raise ConfigurationError, "#{@where} needs a challenger" unless @challenger

        Experiment.new(owner:, name:, target:, goal:, hypothesis: @hypothesis, starts_at: @starts_at,
          ends_at: @ends_at, squawk_on_end: @squawk_on_end, split: @split, challenger: @challenger)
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

      # arguments: as a frozen Hash of argument name (Symbol) => Proc, which transforms that argument's value on a
      # call the challenger answers, before the request is built.
      def argument_transforms(value)
        unless value.is_a?(Hash)
          raise ConfigurationError,
            "#{@where} challenger arguments: needs a Hash of argument name => Proc, got #{value.class}"
        end

        value.to_h { |name, transform| [argument_name(name), argument_transform(name, transform)] }.freeze
      end

      def argument_name(name)
        return name if name.is_a?(Symbol)
        return name.to_sym if name.is_a?(String) && !name.empty?

        raise ConfigurationError,
          "#{@where} challenger arguments: needs a Hash of argument name => Proc, got #{name.inspect} as a key"
      end

      def argument_transform(name, transform)
        return transform if transform.is_a?(Proc)

        raise ConfigurationError,
          "#{@where} challenger arguments: #{name.inspect} needs a Proc, got #{transform.class}"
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
