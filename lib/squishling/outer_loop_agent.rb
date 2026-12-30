# frozen_string_literal: true

module Squishling
  # The around-style hook for tools that must see an LLM request while it is made (a tracing span, a Coolhand
  # declared workload), which squawk's after-the-fact report can't do. An outer-loop agent is any object responding to
  # around(call), which yields once to make the request. See docs/outer-loop-agents.md.
  #
  # around gives an outer-loop agent call metadata (Call) and, back from the yield, the request's token Usage: never the
  # model's output or the method's inputs. One that also responds to invalid_output is told the messages of each
  # rejected response (Rejection), which can quote text the model chose, but never the response itself.
  #
  # The one way an outer-loop agent receives output is a report(output:, metadata:, error:) method it defines on
  # purpose: it is sent the same reports squawk is (see Squawk and .reporter), so an agent that doesn't define it
  # never sees output, however it is configured.
  module OuterLoopAgent
    # The most of one output (the hardened result an exposure or a mismatch's feedback carries, or what an outcome's
    # chosen: and apprentice: hold) that is reported, serialized as JSON. A larger one is left out (or, for an outcome,
    # refused): a partial result would mislead.
    MAX_REPORTED_OUTPUT_BYTES = 64 * 1024

    # What an outer-loop agent is told about one provider request. handed_off is true when squish!, squish_rescue, or a
    # hardened return rejected under both_paths sent the call to the LLM, and false when squish_when or a missing
    # implementation did. role is nil for an escalation attempt, :sample (with sample "a", "b", ...) or :judge, like
    # squawk's metadata. attempt and attempts count the (expanded) escalation path the request belongs to. request is
    # :chat, or :judgment for a System One judge. adapter is the name of the configured adapter the step picked (nil
    # for the default one). call_id identifies the squished call the request belongs to (shared by all its requests),
    # and request_id this one request ("<call_id>.<n>"), so a later report on the call's result (an apprentice's
    # review) can name the request that produced it. apprentice is true for the requests of an apprentice's shadow run
    # (see Apprentice). experiment, arm, and fingerprint name the experiment a request belongs to
    # ("Class#method/name"), the arm that made it (:champion or :challenger), and the challenger's fingerprint (see
    # Experiment); for an apprentice's shadow run they are "Class#method:apprentice", :apprentice, and its fingerprint
    # (see Definition#apprentice_tags); nil otherwise.
    Call = Data.define(:label, :purpose, :harness, :handed_off, :role, :sample, :attempt, :attempts, :model, :provider,
      :request, :adapter, :call_id, :request_id, :apprentice, :experiment, :arm, :fingerprint) do
      def initialize(adapter: nil, call_id: nil, request_id: nil, apprentice: false, experiment: nil, arm: nil,
        fingerprint: nil, **attributes)
        super
      end
    end

    # What an outer-loop agent's block returns: the request's token usage and the model that answered, never the
    # content. A count the provider didn't report is nil. cache_read_tokens and cache_write_tokens are the input tokens
    # served from, and written to, the provider's prompt cache (see Cache), so a hit is visible.
    Usage = Data.define(:input_tokens, :output_tokens, :model, :cache_read_tokens, :cache_write_tokens) do
      def initialize(input_tokens:, output_tokens:, model:, cache_read_tokens: nil, cache_write_tokens: nil)
        super
      end
    end

    # What an outer-loop agent that responds to invalid_output is told about one rejected response: the request that
    # produced it (request_id), where it sat (role, sample, attempt and attempts, as in Call), and errors, the
    # InvalidOutputError::Detail list that went into the re-ask. Messages only: never the response (a Detail with
    # model_derived? true can quote a key name the model chose). apprentice is true for a reply to an apprentice's
    # shadow run (see Call#apprentice).
    Rejection = Data.define(:label, :call_id, :request_id, :role, :sample, :attempt, :attempts, :model, :errors,
      :apprentice)

    # What Squishling knows about one exposed call of an experiment (see Exposure): whether the model's answer was
    # accepted (squished), the tokens of every request it made (input, output, cache_read, cache_write), how long it
    # took (latency_ms, whole milliseconds), how many requests it made (attempts), whether squish_fallback answered
    # (fallback), whether the champion answered because the challenger failed (reverted), and the error class: the one
    # that made the challenger revert, else the one the call raised. error_message is set only when reverted is: the
    # message of a Squishling error (it never carries output), or just the class name of an error of your own that
    # revert_on: named (its message never leaves).
    ExposureFacts = Data.define(:squished, :tokens, :latency_ms, :attempts, :fallback, :reverted, :error,
      :error_message)

    # What an outer-loop agent that responds to outcome is told when the app calls Squishling.record_outcome: the
    # shadow request (request_id) a person's choice is reported against, or the call as a whole (call_id, the id the app
    # gave the call): exactly one of the two is set, the other is nil. Also the answer they chose (chosen) and the
    # apprentice's result if the app passed it (apprentice, else nil), both as plain JSON data, and the app's own id for
    # the person (person, else nil). The app passes these in on purpose; Squishling reads no output for it.
    Outcome = Data.define(:request_id, :call_id, :chosen, :apprentice, :person)

    # What an outer-loop agent that responds to experiment is told about each exposed call of an experiment: a call the
    # champion and the challenger would answer differently, on either arm, once the call is done. experiment is
    # "Class#method/name" and name the experiment's own; arm is :champion or :challenger (the one assigned, also when
    # the champion answered after the challenger failed); fingerprint names the challenger's settings; goal is the
    # experiment's stated goal (a String, or nil; see Experiment.normalize_goal); hypothesis is an
    # Experiment::Hypothesis; unit says how calls are grouped ({ kind: "call" | "input" | "rule", name: }) and
    # unit_bucket which of the 10,000 assignment buckets the call's unit fell in (never the unit's value);
    # traffic_percent the challenger's share when the call was assigned; challenger what it changes ({ changed:,
    # settings: }). call_id and request_ids join it to the call's requests, accepted_request_id is the one whose output
    # was accepted (nil when an implementation answered), and loss_request_id the challenger's last request before it
    # reverted. Never the call's inputs or output. goal defaults to nil, so an Exposure built without it still builds.
    Exposure = Data.define(:experiment, :name, :label, :arm, :fingerprint, :hypothesis, :starts_at, :ends_at,
      :traffic_percent, :unit, :unit_bucket, :challenger, :squawk_on_end, :call_id, :request_ids,
      :accepted_request_id, :loss_request_id, :facts, :occurred_at, :goal) do
      def initialize(goal: nil, **attributes)
        super
      end
    end

    # What an outer-loop agent that responds to experiment_ended is told, once per process, after an experiment's
    # window has closed: from then on every call gets the champion.
    ExperimentEnd = Data.define(:experiment, :name, :label, :fingerprint, :ends_at, :noticed_at)

    BUILT_IN = %i[coolhand].freeze
    # The keywords report is called with (the squawk hook's).
    REPORT_KEYWORDS = Squawk::KEYWORDS

    module_function

    # The outer-loop agent itself, nil (auto-detect), or false (none). A built-in's name (:coolhand), a Hash naming one
    # with its options ({ type: :coolhand, raise_errors: true }), or anything that responds to around is accepted,
    # checked here so a mistake fails at setup, not inside the first request. Returns what to store.
    def validate(agent, where)
      return agent if agent.nil? || agent == false
      return validate_built_in(agent, where) if agent.is_a?(Hash)

      if agent.is_a?(Symbol)
        return agent if BUILT_IN.include?(agent)

        raise ConfigurationError, "#{where} outer-loop agent must be one of #{BUILT_IN.map(&:inspect).join(', ')}, " \
                                  "an object that responds to around, or false, got #{Appendices.describe(agent)}"
      end
      unless agent.respond_to?(:around)
        raise ConfigurationError, "#{where} outer-loop agent must respond to around(call) { ... } (or be false), " \
                                  "got #{Appendices.describe(agent)}"
      end
      validate_report(agent, where)
      agent
    end

    # A built-in agent with options: its type, and only the options it takes, frozen.
    def validate_built_in(agent, where)
      unless agent.each_key.all? { |key| key.is_a?(Symbol) || key.is_a?(String) }
        raise ConfigurationError, "#{where} outer-loop agent Hash needs Symbol or String keys, " \
                                  "got #{agent.keys.inspect}"
      end

      options = agent.transform_keys(&:to_sym)
      type = options.delete(:type)
      unless BUILT_IN.include?(type)
        raise ConfigurationError, "#{where} outer-loop agent Hash needs type: one of " \
                                  "#{BUILT_IN.map(&:inspect).join(', ')}, got #{type.inspect}"
      end
      unknown = options.keys - OuterLoopAgents::Coolhand::OPTIONS
      raise ConfigurationError, "#{where} outer-loop agent #{type.inspect} doesn't take #{unknown.join(', ')}" if
        unknown.any?
      unless [true, false].include?(options.fetch(:raise_errors, false))
        raise ConfigurationError, "#{where} outer-loop agent #{type.inspect} raise_errors: must be true or false"
      end

      { type:, **options }.freeze
    end
    private_class_method :validate_built_in

    # An agent's optional report is called with keywords only, so a mismatch fails at setup, not inside a call.
    def validate_report(agent, where)
      return unless agent.respond_to?(:report)

      KeywordHook.check_parameters(agent.method(:report).parameters, "#{where} outer-loop agent's report",
        REPORT_KEYWORDS)
    end
    private_class_method :validate_report

    # Builds a named outer-loop agent when it is assigned, so a missing gem fails at setup rather than on the first
    # request; with raise_errors: true, also checks the gem can do everything Squishling sends it.
    def check_setup(configured)
      return unless configured.is_a?(Symbol) || configured.is_a?(Hash)

      resolve(configured)
      OuterLoopAgents::Coolhand.check_features! if configured.is_a?(Hash) && configured[:raise_errors]
    end

    # The outer-loop agent that wraps a request: the configured one, the Coolhand outer-loop agent when nothing is
    # configured and Coolhand is loaded and set up, or nil.
    def resolve(configured)
      case configured
      when false then nil
      when nil then OuterLoopAgents::Coolhand.new if OuterLoopAgents::Coolhand.available?
      when Symbol then OuterLoopAgents::Coolhand.new
      when Hash then OuterLoopAgents::Coolhand.new(**configured.except(:type))
      else configured
      end
    end

    # Runs the request inside the resolved outer-loop agent, if there is one. The block runs on the calling thread, so
    # for samples it is the worker thread that makes the request. The outer-loop agent gets the request's Usage back
    # from its yield, not the response, so the model's output can't leave the process through it, and what it returns is
    # ignored, and so is any rescue of the request's error: the error is raised again. An outer-loop agent that never
    # yields would make the request vanish, and one that yields twice would send it twice: both are setup mistakes.
    def around(call)
      agent = resolve(Squishling.config.outer_loop_agent)
      return yield unless agent

      yielded = false
      response = nil
      failure = nil
      agent.around(call) do
        if yielded
          failure = ConfigurationError.new("#{call.label}: #{agent.class}#around must yield only once")
          raise failure
        end

        yielded = true
        begin
          response = yield
        rescue StandardError => e
          failure = e
          raise
        end
        usage(response)
      end
      unless yielded
        raise ConfigurationError,
          "#{call.label}: the #{agent.class} outer-loop agent's around must yield to make the request"
      end

      raise failure if failure # an outer-loop agent can't swallow the request's error: Squishling's taxonomy holds

      response
    end

    # Tells the resolved outer-loop agent about an apprentice's shadow run (see Apprentice::Review), when it takes
    # reviews (responds to apprentice). Its exceptions are its own and propagate.
    def review(review)
      agent = resolve(Squishling.config.outer_loop_agent)
      agent.apprentice(review) if agent.respond_to?(:apprentice)
    end

    # Tells the resolved outer-loop agent what a person did with an apprentice call (see Outcome), when it takes them
    # (responds to outcome). Called on the caller's thread. Its exceptions are its own and propagate.
    def outcome(outcome)
      agent = resolve(Squishling.config.outer_loop_agent)
      agent.outcome(outcome) if agent.respond_to?(:outcome)
    end

    # Tells the resolved outer-loop agent about an exposed call of an experiment (see Exposure), when it takes them
    # (responds to experiment). Called on the call's thread once the call is done. Its exceptions are its own and
    # propagate.
    def exposure(exposure)
      agent = resolve(Squishling.config.outer_loop_agent)
      agent.experiment(exposure) if agent.respond_to?(:experiment)
    end

    # Whether the resolved outer-loop agent lets the experiment (by key, at this fingerprint) keep assigning calls:
    # false only when it responds to experiment_running? and that returns false (why it stopped the test is the
    # agent's business), so an agent without the hook changes nothing. Asked on the call's thread before each call is
    # assigned, so the agent must answer without waiting on a network. Its exceptions are its own and propagate.
    def experiment_running?(key, fingerprint)
      agent = resolve(Squishling.config.outer_loop_agent)
      !agent.respond_to?(:experiment_running?) || agent.experiment_running?(key, fingerprint) != false
    end

    # Tells the resolved outer-loop agent that an experiment's window has closed (see ExperimentEnd), when it takes it
    # (responds to experiment_ended). Its exceptions are its own; the caller (Notices.ended) logs them by class.
    def experiment_ended(ending)
      agent = resolve(Squishling.config.outer_loop_agent)
      agent.experiment_ended(ending) if agent.respond_to?(:experiment_ended)
    end

    # The resolved outer-loop agent's report(output:, metadata:, error:) as a callable, or nil when the agent doesn't
    # define report: the one way output reaches an outer-loop agent, and only by its own choice. A Run sends it the
    # same reports, under the same squawk_on: gate, as the squawk hook (and none when squawk is false for the method),
    # calling it like the hook, with the keywords it declares (all of them when it takes **). It is called on the
    # thread that makes the report, and the agent's exceptions are its own and propagate.
    def reporter
      agent = resolve(Squishling.config.outer_loop_agent)
      agent.method(:report) if agent.respond_to?(:report)
    end

    # Tells the resolved outer-loop agent about a response that failed the output check (see Rejection), when it takes
    # them (responds to invalid_output). Called on the thread that checked the response, before the failure is retried
    # or raised. Its exceptions are its own and propagate.
    def rejected(rejection)
      agent = resolve(Squishling.config.outer_loop_agent)
      agent.invalid_output(rejection) if agent.respond_to?(:invalid_output)
    end

    # An Adapter::Response carries its token counts in a Hash; a judgment (see Adapter::Base#judge) may carry them in
    # an object with input and output instead. Shared with Budget::Tally; not part of the public API.
    def usage(response)
      tokens = response.respond_to?(:tokens) ? response.tokens : nil
      model = response.respond_to?(:model) ? response.model : nil
      Usage.new(input_tokens: token_count(tokens, :input_tokens, :input),
        output_tokens: token_count(tokens, :output_tokens, :output),
        cache_read_tokens: token_count(tokens, :cache_read_tokens, :cache_read),
        cache_write_tokens: token_count(tokens, :cache_write_tokens, :cache_write),
        model: model.respond_to?(:id) ? model.id : model)
    end

    def token_count(tokens, key, reader)
      return tokens[key] if tokens.is_a?(Hash)

      tokens.respond_to?(reader) ? tokens.public_send(reader) : nil
    end
    private_class_method :token_count
  end
end
