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
    # What an outer-loop agent is told about one provider request. handed_off is true when squish! or squish_rescue sent
    # the call to the LLM (typically from a rescue) and false when squish_when or a missing implementation did. role is
    # nil for an escalation attempt, :sample (with sample "a", "b", ...) or :judge, like squawk's metadata. attempt and
    # attempts count the (expanded) escalation path the request belongs to. request is :chat, or :judgment for a System
    # One judge. adapter is the name of the configured adapter the step picked (nil for the default one). call_id
    # identifies the squished call the request belongs to (shared by all its requests), and request_id this one request
    # ("<call_id>.<n>"), so a later report on the call's result (an apprentice's review) can name the request that
    # produced it. apprentice is true for the requests of an apprentice's shadow run (see Apprentice).
    Call = Data.define(:label, :purpose, :harness, :handed_off, :role, :sample, :attempt, :attempts, :model, :provider,
      :request, :adapter, :call_id, :request_id, :apprentice) do
      def initialize(adapter: nil, call_id: nil, request_id: nil, apprentice: false, **attributes)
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

    BUILT_IN = %i[coolhand].freeze
    # The keywords report is called with (the squawk hook's).
    REPORT_KEYWORDS = Squawk::KEYWORDS

    module_function

    # The outer-loop agent itself, nil (auto-detect), or false (none). A built-in's name (:coolhand) or anything that
    # responds to around is accepted, checked here so a mistake fails at setup, not inside the first request.
    def validate(agent, where)
      return agent if agent.nil? || agent == false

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

    # An agent's optional report is called with keywords only, so a mismatch fails at setup, not inside a call.
    def validate_report(agent, where)
      return unless agent.respond_to?(:report)

      KeywordHook.check_parameters(agent.method(:report).parameters, "#{where} outer-loop agent's report",
        REPORT_KEYWORDS)
    end
    private_class_method :validate_report

    # The outer-loop agent that wraps a request: the configured one, the Coolhand outer-loop agent when nothing is
    # configured and Coolhand is loaded and set up, or nil.
    def resolve(configured)
      case configured
      when false then nil
      when nil then OuterLoopAgents::Coolhand.new if OuterLoopAgents::Coolhand.available?
      when Symbol then OuterLoopAgents::Coolhand.new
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

    # A callable that hands a report to the resolved outer-loop agent's report(output:, metadata:, error:), or nil when
    # the agent doesn't define report: the one way output reaches an outer-loop agent, and only by its own choice. A
    # Run sends it the same reports, under the same squawk_on: gate, as the squawk hook (and none when squawk is false
    # for the method). It is called on the thread that makes the report, and the agent's exceptions are its own and
    # propagate. It is called with the keywords report declares (all of them when it takes **).
    def reporter
      agent = resolve(Squishling.config.outer_loop_agent)
      return unless agent.respond_to?(:report)

      report = agent.method(:report)
      ->(**payload) { KeywordHook.call(report, **payload) }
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
