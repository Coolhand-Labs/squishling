# frozen_string_literal: true

module Squishling
  # Apprentice mode: a squished method returns its hardened result, and the LLM runs alongside it on the same inputs
  # (every call, or those its when: picks), so how well the model does against a mature implementation can be measured
  # before it is trusted with any traffic. The two typed results are compared (compare:, or exact equality) and handed
  # to the report hook, and to the outer-loop agent when it takes reviews (the Coolhand outer-loop agent sends the
  # hardened result as feedback on the request that produced the LLM's). See docs/apprentice.md.
  #
  #   squishling apprentice_mode: { when: ->(**) { rand < 0.05 }, report: ->(match:, metadata:, **) { ... } }
  #
  # A shadow run never changes what the caller gets: its failures (the LLM's, a setup mistake, or an exception from
  # when:, compare:, key: or squish_validate) are reported as the hook's error:, never raised, and squish_fallback is
  # not used. Only the report hook's (and an outer-loop agent's) own exceptions propagate, on the inline runner.
  module Apprentice
    KEYS = %i[when compare key report report_baseline_output goal].freeze
    # The keywords the report hook is called with (it gets those it declares, see KeywordHook).
    REPORT_KEYWORDS = %i[ruby llm match outcome error inputs metadata].freeze
    # What a shadow run's answer was next to the hardened one's, when key: names the answer (see .outcome); a run that
    # failed (whatever ended it, so whenever the report's error: is set) is :apprentice_error.
    OUTCOMES = %i[same both_empty baseline_only apprentice_only different apprentice_error].freeze
    # The outcomes that count as a match when key: decides it (no compare:).
    AGREED = %i[same both_empty].freeze
    private_constant :AGREED
    RUNNERS = %i[inline thread].freeze
    # The arm an apprentice's requests are tagged with (see #experiment_key).
    ARM = :apprentice

    # What an outer-loop agent's apprentice(review) is told: the call's result from the hardened path (as plain JSON
    # data; nil when report_baseline_output: false withholds it, see report_baseline_output), whether the LLM's matched
    # it (nil when the LLM failed or compare: raised), the class of the error that ended the shadow run (nil when it
    # completed; the class only, as an InvalidOutputError carries the model's output), and the request that produced the
    # LLM's result (request_id, see OuterLoopAgent::Call; nil when there is none). Then, so the run can be reported as a
    # paired exposure: its outcome by key: (nil without one), its experiment key and fingerprint (see
    # Definition#apprentice_tags; nil when they couldn't be built), settings (what the apprentice sends its requests
    # with, as plain data, see Definition#apprentice_settings), the ids of every request it made, latency_ms (the shadow
    # run; nil when it never started) and baseline_latency_ms (the hardened path), tokens by kind (see TokenCount; nil
    # when it made no request), when it ended (occurred_at), and whether the hardened result may leave the process
    # (report_baseline_output), and the apprentice's stated goal (goal: a String, or nil). Never the model's output. The
    # later members default, so a Review built with the first seven alone (as before they were added) still builds.
    Review = Data.define(:label, :call_id, :request_id, :model, :ruby, :match, :error, :outcome, :experiment,
      :fingerprint, :settings, :request_ids, :latency_ms, :baseline_latency_ms, :tokens, :occurred_at,
      :report_baseline_output, :goal) do
      def initialize(outcome: nil, experiment: nil, fingerprint: nil, settings: nil, request_ids: [], latency_ms: nil,
        baseline_latency_ms: nil, tokens: nil, occurred_at: nil, report_baseline_output: true, goal: nil,
        **attributes)
        super
      end
    end

    # Runs a job on the caller's thread, as part of the call.
    INLINE = lambda(&:call)

    LOCK = Mutex.new
    private_constant :LOCK

    module_function

    # The experiment key an apprentice's requests are tagged with, beside ARM and its fingerprint (see
    # Definition#apprentice_tags): "Class#method:apprentice", so an outer-loop agent can keep shadow traffic apart from
    # the method's served calls and from any squish_experiment ("Class#method/name").
    def experiment_key(label) = "#{label}:#{ARM}"

    # An apprentice_mode: setting, or nil to inherit: false (off), true (on, with the defaults), or a Hash of when:
    # (a Proc, evaluated against the instance with the inputs as keywords; truthy runs the LLM alongside),
    # compare: (a Proc, evaluated against the instance with the hardened and LLM results and the inputs as keywords;
    # truthy for a match), key: (a Proc, evaluated against the instance with one result, giving its answer, which
    # classifies the run, see .outcome), report: (a callable taking keywords, see REPORT_KEYWORDS; false silences
    # an inherited one), report_baseline_output: (true, or false to keep the hardened result from every outer-loop
    # agent, see Review#ruby; config.apprentice_report_baseline_output when left out) and goal: (what decision the
    # shadow test informs, in prose, see Experiment.normalize_goal; sent to the outer-loop agent, never part of the
    # fingerprint). A nil value is the same as leaving the key out.
    def normalize(value, where)
      return value if value.nil? || value == false
      return {}.freeze if value == true

      unless value.is_a?(Hash)
        raise ConfigurationError, "#{where} apprentice_mode must be true, false, or a Hash of " \
                                  "#{KEYS.map { |key| "#{key}:" }.join(', ')}, got #{Appendices.describe(value)}"
      end

      settings = known_keys(value, where).compact # nil inherits, as at every other level; false turns a hook off
      %i[when compare key].each { |key| check_proc(settings[key], "#{where} apprentice_mode #{key}:") }
      validate_report(settings[:report], "#{where} apprentice_mode")
      check_boolean(settings[:report_baseline_output], "#{where} apprentice_mode report_baseline_output:")
      goal = Experiment.normalize_goal(settings[:goal], "#{where} apprentice_mode goal:")
      settings[:goal] = goal if goal
      settings.freeze
    end

    # The settings with Symbol keys; a key that isn't one of KEYS is a ConfigurationError.
    def known_keys(value, where)
      settings = value.transform_keys { |key| key.respond_to?(:to_sym) ? key.to_sym : key }
      unknown = settings.keys - KEYS
      return settings if unknown.empty?

      raise ConfigurationError, "#{where} apprentice_mode: unknown key(s) #{unknown.map(&:inspect).join(', ')}"
    end

    def check_proc(value, what)
      return if value.nil? || value.is_a?(Proc)

      raise ConfigurationError, "#{what} must be a Proc, got #{Appendices.describe(value)}"
    end

    def check_boolean(value, what)
      return if value.nil? || value == true || value == false

      raise ConfigurationError, "#{what} must be true or false, got #{Appendices.describe(value)}"
    end

    def validate_report(hook, where, name: "report")
      KeywordHook.validate(hook, where, name:, keywords: REPORT_KEYWORDS)
    end

    # The settings a method runs with, or nil when apprentice mode is off for it: the method's, merged key by key over
    # the class's (false at the method turns it off; a Hash at the method turns it on even when the class has none).
    def resolve(class_level, method_level)
      return nil if method_level == false
      return class_level || nil if method_level.nil?

      (class_level || {}).merge(method_level).freeze
    end

    # A runner: setting: :inline (the default; nil restores it), :thread (the built-in ThreadRunner), or anything that
    # responds to call(job) and runs the job (a Proc taking no arguments) eventually, e.g. on a thread pool.
    def validate_runner(runner, where)
      return :inline if runner.nil?
      return runner if RUNNERS.include?(runner)
      return runner if !runner.is_a?(Symbol) && runner.respond_to?(:call)

      raise ConfigurationError, "#{where} apprentice_runner must be #{RUNNERS.map(&:inspect).join(' or ')}, or " \
                                "respond to call(job), got #{Appendices.describe(runner)}"
    end

    # The configured runner as something that responds to call(job).
    def runner
      case (configured = Squishling.config.apprentice_runner)
      when :inline then INLINE
      when :thread then thread_runner
      else configured
      end
    end

    # The shared ThreadRunner behind apprentice_runner = :thread, started on first use.
    def thread_runner
      LOCK.synchronize { @thread_runner ||= ThreadRunner.new }
    end

    # Waits until the configured runner has finished the shadow runs it was given, for up to timeout seconds (nil:
    # as long as it takes). Returns whether it finished. Only runners that respond to drain (ThreadRunner does) are
    # waited on; the inline runner has nothing pending. For tests, and for a graceful shutdown. Once they have finished,
    # raises the first error a background run held for the caller (see #hold), so a test's setup mistake fails the
    # test; while runs are still pending, the held errors wait for a later drain.
    def drain(timeout: nil)
      current = runner
      return false unless current.respond_to?(:drain) ? current.drain(timeout:) : true

      held = LOCK.synchronize { (@held || []).tap { @held = [] } }
      raise held.first if held.any?

      true
    end

    # Keeps an error a background run can't absorb or raise (see #unabsorbable?) until the next #drain raises it.
    def hold(error)
      LOCK.synchronize { (@held ||= []) << error }
    end

    # How the LLM's answer compares with the hardened one's, each what key: extracted from its result: :both_empty when
    # neither has one, :baseline_only or :apprentice_only when only one does, else :same or :different (compared as
    # plain data, like two results). See .empty_answer?.
    def outcome(ruby_answer, llm_answer)
      case [empty_answer?(ruby_answer), empty_answer?(llm_answer)]
      when [true, true] then :both_empty
      when [false, true] then :baseline_only
      when [true, false] then :apprentice_only
      else Schema.same?(ruby_answer, llm_answer) ? :same : :different
      end
    end

    # Whether a key: answer is no answer: nil, a String of only whitespace, or an empty collection.
    def empty_answer?(answer)
      return true if answer.nil?
      return answer.strip.empty? if answer.is_a?(String)

      answer.respond_to?(:empty?) && answer.empty?
    end

    def clock
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    # An absorbed error as a log line names it: a Squishling::Error with its message (which carries no model output or
    # provider text), anything else by its class alone, since its message may quote the LLM's result (compare:,
    # squish_validate and the report hook all handle it). The full error still reaches the report hook's error:.
    def describe(error)
      error.is_a?(Squishling::Error) ? "#{error.class}: #{error.message}" : error.class.to_s
    end

    # Errors a shadow run doesn't absorb: those of Squishling::Testing (a test's setup mistake, e.g. an unscripted
    # request), which no squish_fallback absorbs either.
    def unabsorbable?(error)
      !!defined?(Squishling::Testing::Error) && error.is_a?(Squishling::Testing::Error)
    end

    # Called by the Router once a call's hardened path returned its (validated) result, with the Router's
    # frame for the call: starts a shadow run when apprentice mode is on for the method and when: picks this call.
    def shadow(frame, definition, ruby, ruby_seconds)
      settings = definition.apprentice
      return unless settings && Squishling.config.apprentice_enabled

      Shadow.new(frame, definition.for_apprentice, settings, ruby, ruby_seconds).start
    end
  end
end
