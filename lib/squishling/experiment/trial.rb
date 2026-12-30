# frozen_string_literal: true

module Squishling
  class Experiment
    # One call of a method under an experiment: the arm it was assigned, the champion's and the challenger's
    # definitions, and what the call did (requests, tokens, time, how it ended). Router routes the call through #run,
    # which reverts to the champion when the challenger fails and reports the exposure to the outer-loop agent.
    #
    # A call of the same method inside it (recursion) is a nested trial: it runs on the outer call's arm, as part of the
    # outer call (its id, its request numbering, its tokens, its exposure), and never reverts on its own.
    class Trial
      # How much of an error message an exposure carries.
      MAX_MESSAGE = 1_000
      # The challenger settings a squish! argument replaces: the model path is replaced by model: or escalation:.
      PATH = %i[model escalation provider adapter].freeze
      private_constant :PATH

      attr_reader :experiment, :label, :key, :arm, :unit_bucket

      # The trial of a call that its experiment assigns, or nil when the method has no experiment, or its experiment
      # doesn't assign this call (outside its window, experiments disabled, or no unit). outer is the trial of the call
      # this one is nested in, if any. raw is the call's [args, kwargs, block], for an implementation: method.
      def self.start(frame, outer, raw)
        definition = frame.definition
        experiment = definition.klass.squishling_experiment(definition.name)
        return unless experiment
        return new(experiment, frame, raw, arm: outer.answering_arm, outer:) if outer

        forced = Experiment.forced_arm(definition.klass, experiment.name)
        assign(experiment, frame, raw, forced) if forced || experiment.live?(definition)
      end

      # The call's trial on the arm its unit hashes to (or the forced one), or nil when split_by gives no usable unit
      # (Experiment#unit_for warns once). The unit is read before the call id is resolved, so a call left to the
      # champion resolves its id once, as usual.
      def self.assign(experiment, frame, raw, forced)
        definition = frame.definition
        key = experiment.key(definition.label)
        unit = experiment.unit_for(frame.receiver, frame.inputs, definition.label, warn: !forced) if experiment.split
        return if experiment.split && unit.nil? && !forced

        call_id = definition.call_id_for(frame.receiver, frame.inputs, frame.supplied&.call_id) || SecureRandom.uuid
        bucket = Assignment.bucket(key, unit || call_id)
        arm = forced || Assignment.arm(bucket, experiment.challenger.traffic_percent)
        frame.supplied&.assign!(key, arm)
        new(experiment, frame, raw, arm:, call_id:, unit_bucket: bucket)
      end
      private_class_method :assign

      def initialize(experiment, frame, raw, arm:, call_id: nil, unit_bucket: nil, outer: nil)
        @experiment = experiment
        @receiver = frame.receiver
        @inputs = frame.inputs
        @raw = raw
        @arm = arm
        @call_id = call_id
        @unit_bucket = unit_bucket
        @outer = outer
        @supplied = frame.supplied
        @label = frame.definition.label
        @key = experiment.key(@label)
        @champion = frame.definition.for_champion(self)
        @challenger = frame.definition.for_challenger(self, experiment)
        @lock = Mutex.new
        @request_ids = []
        @tokens = TokenCount.new
      end

      def fingerprint = experiment.fingerprint

      # Whether this trial makes its own decisions (a nested one only follows its outer call's arm).
      def challenging? = @outer.nil?

      # The call's id: a nested trial's is its outer call's.
      def call_id = @outer ? @outer.call_id : @call_id

      # Whether the champion is answering because the challenger failed.
      def reverted? = @reverted ? true : false

      # The arm answering the call now: the one assigned, or the champion once the challenger has failed. A nested call
      # runs on it.
      def answering_arm = reverted? ? :champion : arm

      # Whether the challenger answers this call differently from the champion, as far as the call has gone: only those
      # calls are exposures, and only on those does the challenger revert (and skip squish_fallback). A nested trial
      # answers for its outer call.
      def exposed?
        return @outer.exposed? if @outer

        @reverted || @routes_differ || @implementation_differs || @reached_differently ? true : false
      end

      # Routes the call: yields the arm's definition, the implementation to run, and whether to squish the call, and
      # returns what that returns. On the challenger, a failure that may revert (see #revert?) yields again, on
      # the champion. Reports the exposure when the call is done, however it ended.
      def run(impl, &)
        @started = Apprentice.clock
        result = route(impl, &)
      rescue Exception => e # rubocop:disable Lint/RescueException -- recorded on the exposure and re-raised
        @error = e
        deliver(quietly: true) if @started
        raise
      else
        deliver
        result
      end

      # The next request id of the call, "<call_id>.<n>", numbered across both arms (the champion's requests after a
      # revert continue the challenger's, and a nested call's continue its outer call's).
      def next_request_id
        return @outer.next_request_id if @outer

        @lock.synchronize do
          id = "#{call_id}.#{@request_ids.size + 1}"
          @request_ids << id
          id
        end
      end

      # Counts a response's tokens (an Adapter::Response or a judgment). Returns the response.
      def add_usage(response)
        return @outer.add_usage(response) if @outer

        @tokens.add(response)
      end

      # The request whose output the call accepted. A nested call's answer isn't the outer call's.
      def accept!(request_id)
        @accepted_request_id = request_id unless @outer
      end

      # squish_fallback answered the call.
      def fallback_answered!
        @outer ? @outer.fallback_answered! : @fallback = true
      end

      # A squish! (or squish_rescue) is handing the call to the LLM with these overrides. When they replace every
      # setting the challenger changes, the arms send the same request, so the hand-off doesn't count as a difference.
      def handing_off(overrides)
        @covered = covers?(overrides.compact)
        return unless @covered

        Notices.warn_once(:covered, key, "squish!'s own arguments replace everything the challenger changes, so " \
                                         "those calls are the same on both arms and aren't reported")
      end

      # The challenger's request was refused by the input pipeline (error: an InputRejectedError, or a
      # ConfigurationError for a value that isn't plain data) with sent as its inputs. When those are its transformed
      # arguments (not the call's own) and the block, given the call's original inputs, says they go through the same
      # pipeline, the transform's output is what was refused, and #revert? lets the champion answer. Otherwise the
      # error is the champion's to hit as well and nothing changes.
      def input_refused!(error, sent)
        return if @outer || sent.equal?(@inputs) || !arguments_apply?

        @refused = error if yield(@inputs)
      end

      # The call went to the LLM, on the arm it is on (a nested call's counts for its outer call).
      def reached_llm!(differently = default_differently?)
        @covered = false
        return @outer.reached_llm!(differently) if @outer

        @reached_differently = true if differently
      end

      # The challenger's failure_context: setting decided what the LLM is told of a hardened failure differently from
      # the champion's (see FailureContext): this call differs, once it reaches the LLM.
      def failure_context_differs!
        @failure_differs = true
      end

      private

      # Whether this call's own inputs make the challenger differ from the champion. A static setting (model, schema
      # override, another squish! key) always does, once declared; failure_context: only on a call with a hardened
      # failure to tell (see #failure_context_differs!), since any other call sends the same on both arms. An arguments:
      # transform only does for a call that
      # actually passes the argument it names — Arms#resolved_inputs skips any it doesn't, so that call sends the
      # champion's own request and must not count as an exposure (settings_changed? can't be reused here: it answers
      # "did the challenger declare anything at all", a question about the declaration, not this call's inputs).
      def default_differently?
        challenger = @experiment.challenger
        changes = challenger.request_settings.any? || !challenger.schema_override.nil? || arguments_apply?
        (changes || @failure_differs) && !@covered
      end

      # Whether this call's own inputs have any of the challenger's arguments: transforms to apply — the same check
      # Arms#resolved_inputs makes before building the request. Shared by #default_differently? and #covers?, so a
      # squish! hand-off that covers every other setting still isn't "covered" when a transform would still run.
      def arguments_apply?
        @experiment.challenger.arguments.keys.any? { |name| @inputs.key?(name) }
      end

      # The champion's routing (its squish_when) is decided first, then the challenger's rule, on both arms, so the
      # call is known to differ or not before it runs.
      def route(impl, &)
        champion_squish = @champion.firing_guard(@receiver, @inputs)
        challenger_squish = challenger_squish?(champion_squish)
        plan(champion_squish, challenger_squish)
        return yield(@champion, impl, champion_squish) if @arm == :champion

        challenge([@challenger, challenger_impl(impl), challenger_squish], [@champion, impl, champion_squish], &)
      end

      # The champion runs after the rescue clause has ended, so nothing it raises gets the challenger's error as its
      # cause.
      def challenge(challenger, champion, &)
        failed = nil
        begin
          return yield(*challenger)
        rescue StandardError => e
          raise unless revert?(e)

          failed = e
        end
        revert!(failed)
        yield(*champion)
      end

      def challenger_squish?(champion_squish)
        squish = @experiment.challenger.squish
        return champion_squish if squish.equal?(UNSET)
        return squish unless squish.is_a?(Proc)

        @receiver.instance_exec(**@inputs, &squish) ? true : false
      end

      # Which differences between the arms are known before the call runs: how it is routed, and, when both run an
      # implementation, which one.
      def plan(champion_squish, challenger_squish)
        @routes_differ = !champion_squish != !challenger_squish
        @implementation_differs = !@routes_differ && !champion_squish && !@experiment.challenger.implementation.nil?
      end

      def challenger_impl(impl)
        name = @experiment.challenger.implementation
        return impl unless name

        receiver = @receiver
        args, kwargs, block = @raw
        -> { receiver.send(name, *args, **kwargs, &block) }
      end

      # Reverts when the challenger made a difference and failed: a Squishling error worth another try
      # (InvalidOutputError, LLMError), the refusal of the challenger's own transformed arguments (see #input_refused!),
      # or one of your own revert_on: names. Never a setup mistake: the refused-transform case is matched by the very
      # error #input_refused! recorded, so no other ConfigurationError qualifies.
      def revert?(error)
        return false if @outer || !exposed?
        return true if error.is_a?(InvalidOutputError) || error.is_a?(LLMError) || error.equal?(@refused)
        return false if error.is_a?(Error) || (defined?(Testing::Error) && error.is_a?(Testing::Error))

        @experiment.challenger.revert_on.any? { |klass| error.is_a?(klass) }
      end

      def revert!(error)
        @reverted = true
        @loss = error
        @loss_request_id = @request_ids.last
        @accepted_request_id = nil
        @supplied&.accept!(nil) # the challenger's accepted request no longer answers the call
        Squishling.config.logger&.warn(
          "[Squishling] #{key}: the challenger failed (#{error.class}), so the champion answered the call"
        )
      end

      def covers?(overrides)
        challenger = @experiment.challenger
        settings = challenger.request_settings # failure_context: isn't one squish! sets: it has no failure to tell
        return false if challenger.schema_override || arguments_apply? || settings.empty?

        settings.each_key.all? { |setting| replaced?(setting, settings, overrides) }
      end

      def replaced?(setting, settings, overrides)
        return overrides.key?(:model) || overrides.key?(:escalation) if PATH.include?(setting)
        return false if setting == :append_to_purpose # squish!'s sections add to the challenger's
        return (param_keys(settings[:params]) - param_keys(overrides.fetch(:params, {}))).empty? if setting == :params

        overrides.key?(setting)
      end

      # The keys of params as layering spells them. Params.normalize is the check Definition#for_call makes of a squish!
      # call's params, so a value that isn't a Hash is the same ConfigurationError here, a line before for_call. A nil
      # (a challenger declared with `params: nil`, which layering skips) has no keys.
      def param_keys(params)
        return [] if params.nil?

        Params.normalize(params, "#{@label} squish! params").keys
      end

      # Tells the outer-loop agent about the exposure. quietly: when the call is already raising, an exception from the
      # agent is logged (by class) instead of replacing the call's own error.
      def deliver(quietly: false)
        return if @outer || !exposed?

        OuterLoopAgent.exposure(OuterLoopAgent::Exposure.new(
          **@experiment.details(@label), arm:, unit_bucket:, call_id:, request_ids: @request_ids.dup.freeze,
          accepted_request_id: @accepted_request_id, loss_request_id: @loss_request_id, facts:,
          occurred_at: Time.now.utc
        ))
      rescue StandardError => e
        raise unless quietly

        Squishling.config.logger&.warn("[Squishling] #{key}: the outer-loop agent's experiment raised (#{e.class}) " \
                                       "while the call was failing; the call's own error is raised")
      end

      def facts
        error = @loss || @error
        OuterLoopAgent::ExposureFacts.new(
          squished: !@accepted_request_id.nil?, tokens: @tokens.to_h,
          latency_ms: ((Apprentice.clock - @started) * 1000).round, attempts: @request_ids.size,
          fallback: @fallback ? true : false, reverted: reverted?, error: error&.class&.name,
          error_message: loss_message
        )
      end

      # Squishling's own error messages are governed by the output rules (never the response); an error of the
      # developer's own (a revert_on: one) can carry anything, so only its class leaves.
      def loss_message
        return unless @loss

        @loss.is_a?(Error) ? truncated(@loss.message) : @loss.class.to_s
      end

      def truncated(message)
        message.length > MAX_MESSAGE ? "#{message[0, MAX_MESSAGE - 1]}…" : message
      end
    end
  end
end
