# frozen_string_literal: true

module Squishling
  module Apprentice
    # One shadow run: the LLM path of a call whose Ruby result the caller already has. Starts on the caller's thread
    # (when:, then the request is built, so the instance's state is read before the caller moves on; on a background
    # runner the Ruby result and the inputs are copied too, since the caller may change them), and the rest (the
    # requests, validation, compare:, key:, the report) runs as a job on the configured runner. The receiver is the
    # caller's own object, so the job reads it live (as it reads its state in include_when:, compare:, key:, and
    # squish_validate).
    class Shadow
      # What a shadow run absorbs and reports: errors, and a NotImplementedError (a ScriptError) from the developer's
      # callbacks. Not the rest of Exception (an Interrupt, a SignalException, an exit), which still ends the process.
      ABSORBED = [StandardError, NotImplementedError].freeze

      def initialize(frame, definition, settings, ruby, ruby_seconds)
        @frame = frame
        @definition = definition
        @settings = settings
        @ruby = ruby
        @ruby_seconds = ruby_seconds
        @receiver = frame.receiver
        @inputs = frame.inputs
        @runner = Apprentice.runner
        @call_id = frame.call_id
      end

      # Like the LLM path, this runs with the call's frame on :llm: the method called again from a purpose proc runs
      # its Ruby, and squish! is refused.
      def start
        previous = @frame.phase
        @frame.phase = :llm
        begin
          return unless chosen?

          # Copied first, so that whatever fails after it is reported on the copies, not the caller's live objects
          # (unless the copy itself fails: an object whose own #dup raises).
          snapshot! unless @runner.equal?(INLINE)
          @call_id = @definition.call_id_for(@receiver, @inputs, @frame.call_id)
          invoker = Invoker.new(@definition, @receiver, @inputs, call_id: @call_id)
          built = invoker.prepare
        rescue *ABSORBED => e
          raise if Apprentice.unabsorbable?(e)

          return dispatch do
            deliver(llm: nil, match: nil, outcome: failed_outcome, error: e, invoker: nil, llm_seconds: nil)
          end
        ensure
          @frame.phase = previous
        end
        dispatch { perform(invoker, built) }
      end

      private

      def snapshot!
        @ruby = snapshot(@ruby)
        @inputs = copy(@inputs, {}.compare_by_identity, 0)
      end

      # A copy of the Ruby result the caller can't reach: a typed result's nested arrays and hashes stay mutable, and a
      # background job reads it after the call returned. Built like the original (a typed result of the schema).
      def snapshot(ruby)
        schema = @definition.schema
        schema ? schema.build(Schema.plain(ruby), squished: false) : ruby
      end

      # A copy of an input with its Hashes, Arrays, Sets, and Strings copied all the way down (a cycle stays a cycle),
      # so that the caller changing one after the call returned is not seen by compare:, squish_validate,
      # include_when:, or the report. What isn't plain data (a model, a Struct, an Image, an IO) can't be copied
      # without running its code, and is shared: an Image is immutable, and the others are the caller's own objects.
      # An input nested past JSON's own limit is refused here (as the pipeline would), not left to overflow the stack.
      def copy(value, seen, depth)
        return seen[value] if seen.key?(value)

        if depth > Payload::Normalizer::MAX_DEPTH
          raise InputRejectedError.single(Payload::TOO_DEEP, label: @definition.label)
        end

        case value
        when Hash then copy_hash(value, seen, depth)
        when Array, Set then copy_collection(value, seen, depth)
        when String then value.frozen? ? value : value.dup
        else value
        end
      end

      # Each container is recorded before its contents are copied, so one that holds itself reaches its own copy.
      def copy_hash(hash, seen, depth)
        copied = seen[hash] = hash.dup.clear
        hash.each { |key, item| copied[key] = copy(item, seen, depth + 1) }
        copied
      end

      def copy_collection(collection, seen, depth)
        copied = seen[collection] = collection.dup.clear
        collection.each { |item| copied << copy(item, seen, depth + 1) }
        copied
      end

      def chosen?
        condition = @settings[:when]
        condition.nil? || @receiver.instance_exec(**@inputs, &condition)
      end

      # Hands the work to the runner. On the inline runner it is part of the call, so the report hook's own exception
      # reaches the caller. On any other, there is no caller left to raise to: it is logged. A runner that refuses the
      # job (a full pool) drops it, logged, rather than fail the call.
      def dispatch(&work)
        @runner.equal?(INLINE) ? yield : submit(background(work))
      end

      def submit(job)
        @runner.call(job)
      rescue *ABSORBED => e
        Squishling.config.logger&.warn("[Squishling] #{@definition.label} apprentice run dropped: the runner " \
                                       "raised #{e.class}")
      end

      def background(work)
        lambda do
          work.call
        rescue *ABSORBED => e
          next Apprentice.hold(e) if Apprentice.unabsorbable?(e) # raised by the next Apprentice.drain

          Squishling.config.logger&.error("[Squishling] #{@definition.label} apprentice report failed: " \
                                          "#{Apprentice.describe(e)}")
        end
      end

      def perform(invoker, built)
        started = Apprentice.clock
        llm, match, outcome, error = run(invoker, built)
        deliver(llm:, match:, outcome:, error:, invoker:, llm_seconds: Apprentice.clock - started)
      end

      # [the LLM's result, whether it matched, its outcome, nil], or [what it got to, nil, its outcome, the error that
      # ended it].
      def run(invoker, built)
        llm = nil
        Router.within(@receiver, @definition, @inputs) do
          llm = invoker.call(built)
          outcome = classify(llm)
          [llm, compare(llm, outcome), outcome, nil]
        end
      rescue *ABSORBED => e
        raise if Apprentice.unabsorbable?(e)

        [llm, nil, failed_outcome, e]
      end

      # The run's outcome by key: (see Apprentice.outcome), or nil when there is no key:.
      def classify(llm)
        key = @settings[:key]
        key && Apprentice.outcome(@receiver.instance_exec(@ruby, &key), @receiver.instance_exec(llm, &key))
      end

      def failed_outcome = (:apprentice_error if @settings[:key])

      # compare: decides, else the outcome (when key: names the answer), else the two results' data.
      def compare(llm, outcome)
        compare = @settings[:compare]
        if compare
          !!@receiver.instance_exec(@ruby, llm, **@inputs, &compare)
        elsif outcome
          AGREED.include?(outcome)
        else
          Schema.same?(@ruby, llm)
        end
      end

      def deliver(llm:, match:, outcome:, error:, invoker:, llm_seconds:)
        finished_at = Time.now.utc
        # A nil `llm` is a result too (a nullable schema) when the run succeeded, and has an origin; after a failure it
        # is just "none", and an earlier sample's request id would mislead.
        origin = invoker&.origin(llm) unless error && llm.nil?
        # The invoker has no id until its Run starts; a failure before that still reports the one resolved above.
        call_id = invoker&.call_id || @call_id
        log(match, error)
        metadata = { label: @definition.label, call_id:, request_id: origin&.request_id, model: origin&.model,
                     ruby_seconds: @ruby_seconds, llm_seconds: }
        report = { ruby: @ruby, llm:, match:, outcome:, error:, inputs: @inputs, metadata: }
        hook = @settings.fetch(:report) { Squishling.config.apprentice_report }
        KeywordHook.call(hook, **report) if hook
        Squishling.config.apprentice_listener&.call(**report)
        review(Review.new(label: @definition.label, call_id:, request_id: origin&.request_id, model: origin&.model,
          match:, error: error&.class, outcome:, **identity, **measures(invoker, llm_seconds, finished_at),
          **baseline, goal: @settings[:goal]))
      end

      # The outer-loop agent hears the review when it takes them (see OuterLoopAgent.review).
      def review(review)
        OuterLoopAgent.review(review)
      end

      # The apprentice's experiment key, fingerprint, and settings, or nils when they can't be built (the settings come
      # from the same declarations as the fingerprint). A run that reached its request built the tags there (see
      # Definition#apprentice_tags), so what stops them was its reported error; a run that ended before that (when: or
      # preparing the request raised) drops them without a log here, and its next run to reach a request reports it.
      def identity
        tags = @definition.apprentice_tags
        { experiment: tags[:experiment], fingerprint: tags[:fingerprint], settings: @definition.apprentice_settings }
      rescue *ABSORBED
        { experiment: nil, fingerprint: nil, settings: nil }
      end

      # What the run cost: its requests, how long each path took, and its tokens (none before it made a request).
      def measures(invoker, llm_seconds, finished_at)
        request_ids = invoker ? invoker.request_ids : []
        { request_ids:, latency_ms: milliseconds(llm_seconds), baseline_latency_ms: milliseconds(@ruby_seconds),
          tokens: (invoker.tokens if request_ids.any?), occurred_at: finished_at }
      end

      # The Ruby result as plain data, unless report_baseline_output: false (the method's, else the class's, else
      # config.apprentice_report_baseline_output) keeps it in the process.
      def baseline
        shared = @settings.fetch(:report_baseline_output) { Squishling.config.apprentice_report_baseline_output }
        { ruby: (Schema.plain(@ruby) if shared), report_baseline_output: shared }
      rescue JSON::JSONError, EncodingError
        # A result JSON can't hold (NaN from a method with no output_schema) is left out, never raised to the caller.
        { ruby: nil, report_baseline_output: shared }
      end

      def milliseconds(seconds) = seconds && (seconds * 1000).round

      def log(match, error)
        logger = Squishling.config.logger
        return unless logger

        if error
          logger.warn("[Squishling] #{@definition.label} apprentice LLM run failed: #{Apprentice.describe(error)}")
        else
          logger.debug("[Squishling] #{@definition.label} apprentice: the LLM #{match ? 'matched' : 'differed'}")
        end
      end
    end
  end
end
