# frozen_string_literal: true

module Squishling
  class Configuration
    include FailureContext::Settings

    # Prompt caching up to the end of the system prompt (Cache's :system), the default_cache of a fresh configuration.
    DEFAULT_CACHE = { scope: :system }.freeze

    # Model used by every squishling class that doesn't declare its own (a single attempt).
    # When neither this nor default_escalation is set, the adapter's own default model is used.
    attr_reader :default_model

    # Models tried in order by every squishling class that doesn't declare its own, e.g.
    #   [{ model: "claude-haiku-4-5", attempts: 2 }, "claude-sonnet-5-5", "claude-opus-5-5"]
    # See ModelPath. default_model and default_escalation set the same thing: assigning one clears the other.
    attr_reader :default_escalation

    # The validated default_model or default_escalation steps (nil when neither is set).
    attr_reader :default_model_path

    # Provider for default_model/default_escalation steps that don't name their own (e.g. :openai). What it means is
    # up to the adapter: the RubyLLM adapter needs it only for models missing from RubyLLM's registry, and the
    # OpenAI-compatible adapter ignores it.
    attr_accessor :default_provider

    # Generation params applied to every call, overridable per class and per method.
    # :temperature, :max_output_tokens and :thinking ({ effort:, budget: }) are portable and translated by the
    # adapter for its provider; any other key (top_p, seed, ...) is passed to the provider as-is.
    attr_reader :default_params

    # Whether requests ask the provider to cache the stable prompt: :system (the default: up to the end of the system
    # prompt), true (up to the end of the whole request), false, or a Hash of options such as
    # { scope: :system, ttl: "1h" } (see Cache). Overridable per class, per method, per escalation step, and per
    # squish! call.
    attr_reader :default_cache

    # Whether a reply wrapped in a markdown code fence (```json ... ```) is accepted: false (the default) makes it
    # invalid output, retried or escalated like any other; true accepts exactly that one wrapper (see CodeFence), for
    # models or servers without native structured output. Overridable per class, per method, and per escalation step.
    attr_reader :default_code_fence

    # Whether the tokens a request reads from the provider's prompt cache count toward max_total_input_tokens: false
    # (the default) leaves them out, true counts them. Tokens written to the cache always count (see Budget).
    attr_reader :budget_counts_cache_reads

    # How every squishling class that doesn't declare its own harness uses its escalation (see Harness):
    # :escalation (the default), :squishsum, :judged_squishsum, a harness you registered, or a Hash with type: and
    # its options.
    attr_reader :default_harness

    # Most output tokens, and most input tokens, one squished call may use across all its requests (nil, the default,
    # sets no limit). A call that has used this many stops with a BudgetExhaustedError instead of making another
    # attempt; overridable per class, method and squish! call (see Budget).
    attr_reader :default_max_total_output_tokens, :default_max_total_input_tokens

    # Optional Logger for routing and escalation decisions.
    attr_accessor :logger

    # Optional callable run after each LLM attempt (narrowed by squawk_on), and once more when a token budget or a
    # disagreement stops the call, with the raw output (see Squawk), e.g.
    #   ->(output:, metadata:, error:) { Tracer.record(output, metadata, error) }
    attr_reader :squawk

    # The sanitizers every squished method runs before any of its class's or its own (see
    # ClassMethods#squish_sanitize), and the most files, the most bytes in one file, and the most bytes in all of a
    # call's files together, a call may send (nil lifts a limit). A call over one raises InputRejectedError before any
    # request.
    attr_reader :sanitizers, :max_files, :max_file_bytes, :max_total_file_bytes

    # Which attempts reach the squawk hook: :all (the default), :rejections (attempts that errored), :retries (those
    # plus any accepted attempt after the first), :final (the last attempt the escalation allows), or a list of
    # them. Also settable per class and per method.
    attr_reader :squawk_on

    # Optional around-style hook wrapped around every provider request (see OuterLoopAgent): an object responding to
    # around(call) { ... }, or :coolhand. nil (the default) uses the Coolhand outer-loop agent when the coolhand gem is
    # loaded and configured, and nothing otherwise; false never wraps.
    attr_reader :outer_loop_agent

    # Whether squish_validate (and the schema) hold the hardened path's return too, so both paths meet the same rules,
    # and a hardened return they reject is handed to the LLM with the draft and the problems. false by default: the
    # hardened path's return is checked against the schema only, and a rejection raises. A class decides for itself
    # with `squish_validate both_paths: true` (or false).
    def validate_both_paths = @validate_both_paths || false

    # The report hook of every apprentice (see Apprentice) that doesn't declare its own: a callable taking keywords
    # (ruby:, llm:, match:, outcome:, error:, inputs:, metadata:), e.g. ->(match:, metadata:, **) { Stats.record(...) }.
    attr_reader :apprentice_report

    # Where an apprentice's shadow run (see Apprentice) runs: :inline (the default; on the caller's thread, after the
    # hardened result), :thread (the built-in Apprentice::ThreadRunner, so the caller doesn't wait), or anything that
    # responds to call(job) and runs the job eventually, e.g. ->(job) { pool.post(&job) }.
    attr_reader :apprentice_runner

    # Whether an apprentice's hardened result goes to the outer-loop agent (see Apprentice::Review#ruby, which the
    # Coolhand agent sends as baseline_output and revised_output): true (the default), or false to keep it in the
    # process for every apprentice that doesn't declare its own report_baseline_output:.
    attr_reader :apprentice_report_baseline_output

    # Whether apprentice mode runs at all: true (the default), or false to stop every shadow run, whatever the classes
    # declare (a kill switch, and what Squishling::Testing.disable_apprentice! sets for a test suite).
    attr_reader :apprentice_enabled

    # Whether experiments assign calls at all: true (the default), or false to send every call to the champion, whatever
    # the classes declare (a kill switch, and what Squishling::Testing sets for a test suite; see Experiment).
    attr_reader :experiments_enabled

    # Whether the Coolhand outer-loop agent sends a disliking feedback for each message of every rejected response (see
    # OuterLoopAgents::Coolhand#invalid_output): true (the default), or false to leave rejections out of Coolhand.
    # It changes nothing for other outer-loop agents, which are told of rejections whatever it says.
    attr_reader :coolhand_rejection_feedback

    # Squishling::Testing only: a callable told every apprentice report (with the report hook's keywords), after the
    # report hook, whichever hook the class declares (see Testing.with_apprentice).
    attr_accessor :apprentice_listener

    # How Squishling reaches a model (see Adapter): :ruby_llm, :openai_compatible, an adapter you registered, a Hash
    # with type: and that adapter's options, or an adapter instance. nil (the default) uses RubyLLM when the ruby_llm
    # gem is available. Built when assigned, so a mistake fails at setup rather than on the first request.
    # An Array of those is a list of candidates (see Adapter::Candidates), e.g.
    #   config.adapter = [{ type: :apple_fm, ignore_unsupported_params: true }, :ruby_llm]
    # of which the first that is registered, has its gem, and is #available? is used; one that isn't is skipped, and a
    # list with none usable is a ConfigurationError when the adapter is first needed (an empty list, or a bad entry, is
    # one when assigned). The SQUISHLING_ADAPTER environment variable (see Adapter::Override) names an adapter that
    # replaces whatever this resolves to.
    attr_reader :adapter

    # More adapters, by name, for escalation steps that pick one with adapter: (see ModelPath), e.g.
    #   config.adapters = { local: { type: :openai_compatible, base_url: "http://localhost:11434/v1" }, claude: :claude_code }
    # Each value is an adapter, a registered name, or a Hash with type: (not a list of candidates). A step without
    # adapter: uses config.adapter (or the adapter SQUISHLING_ADAPTER names). Built when assigned.
    attr_reader :adapters

    # Squishling::Testing only: when set, every adapter name resolves to this adapter, so a scripted adapter answers
    # for steps that pick another one.
    attr_accessor :adapter_override

    # The value when it is true or false; anything else (nil included) is a ConfigurationError naming what was set.
    def self.boolean!(what, value)
      return value if [true, false].include?(value)

      raise ConfigurationError, "#{what} must be true or false, got #{value.inspect}"
    end

    def initialize
      @adapter = nil
      @adapters = {}.freeze
      @adapter_override = nil
      @detected_adapter = nil
      @override = Adapter::Override.new
      @adapter_lock = Mutex.new
      @outer_loop_agent = nil
      @default_model = nil
      @default_escalation = nil
      @default_model_path = nil
      @default_provider = nil
      @default_params = {}
      @default_cache = DEFAULT_CACHE
      @default_code_fence = false
      @budget_counts_cache_reads = false
      @default_harness = nil
      @logger = nil
      @squawk = nil
      @squawk_on = :all
      @sanitizers = [].freeze
      @max_files = 20
      @max_file_bytes = 20_000_000
      @max_total_file_bytes = 100_000_000
      @apprentice_report = nil
      @apprentice_runner = :inline
      @apprentice_report_baseline_output = true
      @apprentice_enabled = true
      @experiments_enabled = true
      @coolhand_rejection_feedback = true
      @apprentice_listener = nil
    end

    def default_model=(model)
      @default_model_path = ModelPath.from_model(model, "default_model")
      @default_escalation = nil
      @default_model = model
    end

    def default_escalation=(escalation)
      @default_model_path = ModelPath.from_escalation(escalation, "default_escalation")
      @default_model = nil
      @default_escalation = escalation
    end

    def validate_both_paths=(enabled)
      @validate_both_paths = boolean!(:validate_both_paths, enabled)
    end

    def adapter=(adapter)
      built = build_adapter(adapter)
      @adapter_lock.synchronize do
        @adapter = built
        @detected_adapter = nil
      end
    end

    def adapters=(named)
      unless named.nil? || named.is_a?(Hash)
        raise ConfigurationError, "Squishling.configure: adapters must be a Hash of name => adapter, got #{named.class}"
      end

      built = {}
      (named || {}).each do |name, adapter|
        key = adapter_key(name, built)
        built[key] = Adapter.build(adapter, "Squishling.configure adapters[#{key.inspect}]")
      end
      @adapter_lock.synchronize { @adapters = built.freeze }
    end

    # The adapter a step's adapter: names (nil is the default one, see #resolved_adapter). Raises ConfigurationError
    # for a name that isn't configured. Squishling::Testing's adapter_override answers for every name, the
    # SQUISHLING_ADAPTER override included; otherwise a step that names an adapter gets it, whatever the variable says.
    def adapter_for(name)
      @adapter_override || (name.nil? ? resolved_adapter : named_adapter(name))
    end

    # The adapter configured under a name, whatever Squishling::Testing routes to. Raises ConfigurationError for a name
    # that isn't configured.
    def named_adapter(name)
      named = @adapter_lock.synchronize { @adapters }
      named.fetch(name) do
        known = named.empty? ? "none; set config.adapters" : named.keys.map(&:inspect).join(", ")
        raise ConfigurationError, "unknown adapter #{name.inspect} (configured: #{known})"
      end
    end

    # The adapter requests go through: the one SQUISHLING_ADAPTER names, else the configured one (the first usable of a
    # list of candidates), else RubyLLM's (when its gem is available) built on first use. Raises ConfigurationError when
    # there is none, naming why.
    def resolved_adapter
      override = Adapter::Override.requested
      if override
        adapters, current, detected = @adapter_lock.synchronize { [@adapters, @adapter, @detected_adapter] }
        return @override.adapter(override, adapters:, current:, detected:)
      end

      chosen = @adapter_lock.synchronize { @adapter || (@detected_adapter ||= Adapter.detect) }
      chosen.is_a?(Adapter::Candidates) ? chosen.select : chosen
    end

    def default_max_total_output_tokens=(tokens)
      @default_max_total_output_tokens = Budget.build("default_max_total_output_tokens", output: tokens)[:output]
    end

    def default_max_total_input_tokens=(tokens)
      @default_max_total_input_tokens = Budget.build("default_max_total_input_tokens", input: tokens)[:input]
    end

    # The configured limits as a Budget level.
    def default_budget
      { output: default_max_total_output_tokens, input: default_max_total_input_tokens }.compact
    end

    def squawk=(hook)
      @squawk = Squawk.validate(hook, "Squishling.configure")
    end

    # One sanitizer, or a list of them (run in order).
    def sanitizer=(hooks)
      @sanitizers = Array(hooks).map { |hook| Sanitizer.validate(hook, "Squishling.configure") }.freeze
    end

    def max_files=(limit)
      @max_files = positive_or_nil(limit, "max_files")
    end

    def max_file_bytes=(limit)
      @max_file_bytes = positive_or_nil(limit, "max_file_bytes")
    end

    def max_total_file_bytes=(limit)
      @max_total_file_bytes = positive_or_nil(limit, "max_total_file_bytes")
    end

    def squawk_on=(on)
      @squawk_on = Squawk.validate_on(on, "Squishling.configure") || :all
    end

    def apprentice_report=(hook)
      @apprentice_report = Apprentice.validate_report(hook, "Squishling.configure", name: "apprentice_report") || nil
    end

    def apprentice_runner=(runner)
      @apprentice_runner = Apprentice.validate_runner(runner, "Squishling.configure:")
    end

    def outer_loop_agent=(agent)
      agent = OuterLoopAgent.validate(agent, "Squishling.configure")
      OuterLoopAgent.check_setup(agent)
      @outer_loop_agent = agent
    end

    def default_params=(params)
      @default_params = Params.normalize(params, "default_params")
    end

    # nil restores the default (:system).
    def default_cache=(cache)
      @default_cache = cache.nil? ? DEFAULT_CACHE : Cache.normalize(cache, "default_cache")
    end

    # The options that take true or false; unlike default_cache=, nil is not accepted.
    %i[budget_counts_cache_reads default_code_fence apprentice_report_baseline_output apprentice_enabled
       experiments_enabled coolhand_rejection_feedback].each do |name|
      define_method(:"#{name}=") { |value| instance_variable_set(:"@#{name}", boolean!(name, value)) }
    end

    def default_harness=(harness)
      @default_harness = harness.nil? ? nil : Harness.normalize(harness, "default_harness")
    end

    MAX_RETRIES_REMOVED = "max_retries was removed; use default_escalation (or a class/method escalation:) " \
                          "with attempts:, e.g. [{ model: \"claude-haiku-4-5\", attempts: 2 }]"

    # Removed: the escalation decides how many attempts run.
    def max_retries
      raise ConfigurationError, MAX_RETRIES_REMOVED
    end

    def max_retries=(_value)
      raise ConfigurationError, MAX_RETRIES_REMOVED
    end

    private

    # What config.adapter= takes: nil, a list of candidates (or one built already), or one adapter.
    def build_adapter(value)
      case value
      when nil, Adapter::Candidates then value
      when Array then Adapter::Candidates.build(value, "Squishling.configure")
      else Adapter.build(value, "Squishling.configure")
      end
    end

    # A limit: a positive Integer, or nil for none.
    def positive_or_nil(value, name)
      return value if value.nil? || (value.is_a?(Integer) && value.positive?)

      raise ConfigurationError, "Squishling.configure: #{name} must be a positive Integer or nil, got #{value.inspect}"
    end

    def boolean!(name, value)
      self.class.boolean!("Squishling.configure: #{name}", value)
    end

    # An adapters: name as a Symbol; a blank or non-name key, or one already in taken, is a ConfigurationError.
    def adapter_key(name, taken)
      unless (name.is_a?(Symbol) || name.is_a?(String)) && !name.to_s.strip.empty?
        raise ConfigurationError, "Squishling.configure: an adapter name must be a Symbol, got #{name.inspect}"
      end

      key = name.to_sym
      raise ConfigurationError, "Squishling.configure: adapters names #{key.inspect} twice" if taken.key?(key)

      key
    end
  end
end
