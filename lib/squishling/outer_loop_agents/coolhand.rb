# frozen_string_literal: true

module Squishling
  module OuterLoopAgents
    # Declares each request's workload and template to Coolhand (Coolhand.with_context), so Coolhand files the logged
    # call under them instead of matching it to a template. The workload is the squished method ("Class#method",
    # described as that, plus "(rescue)" when squish! handed the call over); the template is the call's place in it:
    # "Class#method/squish:L2" (an escalation attempt), "/sample:a", or "/judge". The model isn't in the key: it's on
    # the log, and the place is the stable identity. With coolhand 0.12.0+ (Coolhand.with_context(client_unique_id:)),
    # each log also carries the request's id (OuterLoopAgent::Call#request_id), and an apprentice's review (see
    # Apprentice) is sent as feedback on the request that produced the LLM's result: the Ruby result as the revised
    # output when they differ. Each message of a rejected response (see #invalid_output) is sent as disliking feedback
    # on its request too. Under an experiment (see Experiment), each log is tagged with the experiment, arm, and
    # fingerprint (with a coolhand gem whose with_context takes experiment:), each exposure and the experiment's
    # registration go to Coolhand.experiment_service (when the gem has one), and a challenger that reverted is sent
    # as disliking feedback on its last request. Every feedback Squishling sends is marked creator_type: "agent", so
    # Coolhand doesn't count it as a person's verdict. Used automatically when the coolhand gem is loaded and
    # configured (see OuterLoopAgent.resolve). See docs/coolhand.md.
    class Coolhand
      REPORTER = "squishling"

      # Coolhand rejects keys longer than this.
      MAX_KEY_LENGTH = 255

      # A feedback's explanation is cut to this, since a validate: message can interpolate a long value.
      MAX_EXPLANATION_LENGTH = 1_000

      # How many rejected responses' feedback can be waiting to be sent at once; one beyond that is dropped and logged.
      MAX_PENDING_FEEDBACK = 100

      # Marks every feedback Squishling sends as an agent's, not a person's.
      CREATOR_TYPE = "agent"
      # Who sends the feedback for a challenger that reverted (counted by Coolhand from the exposure, not again here).
      EXPERIMENT_CREATOR = "squishling-experiment"

      FEEDBACK_LOCK = Mutex.new
      EXPERIMENTS_LOCK = Mutex.new
      private_constant :FEEDBACK_LOCK, :EXPERIMENTS_LOCK

      # Whether Coolhand is loaded, new enough to declare workloads, and set up to send logs.
      def self.available?
        return false unless defined?(::Coolhand) && ::Coolhand.respond_to?(:with_context)

        configuration = ::Coolhand.respond_to?(:configuration) && ::Coolhand.configuration
        return false unless configuration

        configuration.enabled != false && !configuration.api_key.to_s.strip.empty?
      rescue StandardError
        # Nobody asked for this outer-loop agent, so a Coolhand that can't say whether it's set up isn't ours to break.
        false
      end

      # Whether the coolhand gem can tag a log with Squishling's id for the request, which feedback then names.
      def self.client_ids? = context_keyword?(:client_unique_id)

      # Whether the coolhand gem's with_context can tag a log with its experiment (experiment_key:, arm:, fingerprint:),
      # which it stores in coolhand_declared, next to the declared template.
      def self.experiment_tags? = %i[experiment_key arm fingerprint].all? { |name| context_keyword?(name) }

      # Whether Coolhand.with_context takes the keyword.
      def self.context_keyword?(keyword)
        ::Coolhand.method(:with_context).parameters.any? do |type, name|
          KeywordHook::KEYWORD_TYPES.include?(type) && name == keyword
        end
      rescue StandardError
        false
      end
      private_class_method :context_keyword?

      # Whether the coolhand gem takes experiment registrations, exposures, and endings (Coolhand.experiment_service,
      # with register, expose, and ended, each queued by the gem like its logs).
      def self.experiment_service?
        ::Coolhand.respond_to?(:experiment_service)
      end

      # Whether this process has registered the experiment at this fingerprint and traffic_percent (a ramp is sent
      # again, so Coolhand knows the share it should see).
      def self.registered?(key, fingerprint, traffic_percent)
        EXPERIMENTS_LOCK.synchronize { (@registered ||= {}).key?([key, fingerprint, traffic_percent]) }
      end

      # Marks the experiment registered, once Coolhand took the registration (so one that failed is sent again with the
      # next exposure; two threads may both send it, which Coolhand upserts).
      def self.registered!(key, fingerprint, traffic_percent)
        EXPERIMENTS_LOCK.synchronize { (@registered ||= {})[[key, fingerprint, traffic_percent]] = true }
      end

      # Forgets which experiments this process registered. For tests.
      def self.reset_experiments!
        EXPERIMENTS_LOCK.synchronize { @registered = {} }
      end

      # The one background worker behind every Coolhand outer-loop agent's rejection feedback (OuterLoopAgent.resolve
      # builds an agent per request, so it can't be held by one): a single thread draining a bounded queue, started on
      # first use. A burst of rejections, or a slow Coolhand, queues up to MAX_PENDING_FEEDBACK batches and drops the
      # rest.
      # Internal (not public API); tests wait on it with .drain.
      def self.feedback_runner
        FEEDBACK_LOCK.synchronize do
          @feedback_runner ||= Apprentice::ThreadRunner.new(size: 1, max_queue: MAX_PENDING_FEEDBACK,
            name: "Coolhand feedback")
        end
      end

      # Waits until the feedback queued so far has been sent, for up to timeout seconds (nil: as long as it takes).
      # Returns whether it has (true when none was ever queued). For tests and a graceful shutdown.
      def self.drain(timeout: nil)
        runner = FEEDBACK_LOCK.synchronize { @feedback_runner }
        runner.nil? || runner.drain(timeout:)
      end

      # Drops the shared worker, so the next feedback starts a fresh one. For tests, when a spec left it stuck.
      def self.reset_feedback_runner!
        FEEDBACK_LOCK.synchronize { @feedback_runner = nil }
      end

      def self.load_library
        require "coolhand"
      end
      private_class_method :load_library

      # Raises ConfigurationError when the coolhand gem is missing or too old to declare workloads.
      def initialize
        self.class.send(:load_library) unless defined?(::Coolhand)
        return if ::Coolhand.respond_to?(:with_context)

        raise ConfigurationError, "outer_loop_agent :coolhand needs a coolhand gem version with " \
                                  "Coolhand.with_context (declared workloads); upgrade the coolhand gem"
      rescue LoadError
        raise ConfigurationError,
          "outer_loop_agent :coolhand needs the coolhand gem; add `gem \"coolhand\"` to your Gemfile"
      end

      def around(call, &)
        workload = call.label
        template = "#{workload}/#{role_key(call)}"
        return yield unless declarable?(workload) && declarable?(template)

        declared = {
          reporter: REPORTER,
          workload: { key: workload, name: workload, description: description(call) },
          template: { key: template, name: "#{workload} · #{role_name(call)}" }
        }
        declared[:client_unique_id] = call.request_id if call.request_id && self.class.client_ids?
        if call.experiment && self.class.experiment_tags?
          declared.merge!(experiment_key: call.experiment, arm: call.arm.to_s, fingerprint: call.fingerprint)
        end
        ::Coolhand.with_context(**declared, &)
      end

      # Sends an apprentice's review (see Apprentice::Review) as feedback on the request that produced the LLM's
      # result, found by its client id: liked when it matched the Ruby result, otherwise disliked with the Ruby result
      # as the revised output. Nothing is sent without such a request (the LLM failed), without a verdict (compare:
      # raised), or with a coolhand gem that can't tag logs with client ids. It is sent right away, from the shadow
      # run's job, with no Coolhand.flush (which waits on every queued log and can't confirm delivery). Coolhand 0.13+
      # makes feedback that names a client_unique_id wait for that request's own log when it was queued in this
      # process, and skips it if that log failed; on 0.12 the feedback can arrive before its log, and attaching it then
      # is up to the Coolhand server, which matches the two by client_unique_id. Coolhand's feedback call returns nil
      # on a failure instead of raising, and nothing here retries it.
      def apprentice(review)
        return if review.request_id.nil? || review.match.nil?
        return unless self.class.client_ids? && ::Coolhand.respond_to?(:feedback_service)

        feedback = {
          client_unique_id: review.request_id,
          sentiment: review.match ? "like" : "dislike",
          explanation: "#{review.label}'s Ruby implementation " \
                       "#{review.match ? 'returned the same result' : 'returned the revised output'} " \
                       "(Squishling apprentice)",
          creator_unique_id: REPORTER,
          creator_type: CREATOR_TYPE
        }
        feedback[:revised_output] = JSON.generate(review.ruby) unless review.match
        ::Coolhand.feedback_service.create_feedback(feedback)
      end

      # Sends each message of a rejected response (see OuterLoopAgent::Rejection) as a disliking feedback on the request
      # that produced it, with the message as its explanation. The messages are the ones that went back to the model:
      # the parse, schema, field validate: and squish_validate failures (the cap's "and N more" notice is skipped).
      # Nothing is sent without a request id, with a coolhand gem that can't tag logs with client ids, or when
      # config.coolhand_rejection_feedback is false.
      # The feedback goes from one background worker (see .feedback_runner), in order: each one is an HTTP request,
      # which the call shouldn't wait on (newer coolhand gems also hold feedback until its log has been delivered, up
      # to a timeout; with 0.12 it can arrive before the log it names, as the apprentice's does). At most
      # MAX_PENDING_FEEDBACK rejections wait at once: a burst of them, or a slow Coolhand, drops the rest (logged), so
      # a model that keeps failing can't pile up threads. The worker's own failures (finding the service included) are
      # logged, never raised, since the call it belongs to is still running. A process that exits right after the call
      # gives the feedback still waiting a few seconds to be sent.
      # The messages can quote text the model chose (see OuterLoopAgent::Rejection), which Coolhand already holds in the
      # logged response.
      def invalid_output(rejection)
        return if rejection.request_id.nil? || !Squishling.config.coolhand_rejection_feedback
        return unless self.class.client_ids? && ::Coolhand.respond_to?(:feedback_service)

        feedbacks = rejection.errors.reject { |detail| detail.source == :squishling }.map do |detail|
          rejection_feedback(rejection, detail)
        end
        return if feedbacks.empty?

        send_in_background { create_feedbacks(feedbacks) }
      end

      # Sends an experiment's exposure (see OuterLoopAgent::Exposure) to Coolhand.experiment_service, after the
      # experiment's registration the first time this process sees it at this fingerprint and traffic_percent; and, when
      # the challenger reverted, a disliking feedback with the error's message on the challenger's last request (unless
      # config.coolhand_rejection_feedback is false). Coolhand counts the loss once, from the exposure's reverted.
      # The service is asked on the call's thread (the gem queues what it sends); the feedback goes from the background
      # worker. Failures are logged, never raised.
      def experiment(exposure)
        if self.class.experiment_service?
          service_call do |service|
            revision = [exposure.experiment, exposure.fingerprint, exposure.traffic_percent]
            unless self.class.registered?(*revision)
              service.register(ExperimentPayloads.registration(exposure))
              self.class.registered!(*revision)
            end
            messages = Squishling.config.coolhand_rejection_feedback
            service.expose(ExperimentPayloads.exposure(exposure, messages:))
          end
        end
        feedback = loss_feedback(exposure)
        send_in_background { create_feedbacks([feedback]) } if feedback
      end

      # Tells Coolhand.experiment_service, once per process, that the experiment's window has closed.
      def experiment_ended(ending)
        return unless self.class.experiment_service?

        service_call { |service| service.ended(ExperimentPayloads.ending(ending)) }
      end

      private

      def loss_feedback(exposure)
        facts = exposure.facts
        return unless facts.reverted && exposure.loss_request_id && Squishling.config.coolhand_rejection_feedback
        return unless self.class.client_ids? && ::Coolhand.respond_to?(:feedback_service)

        explanation = "#{exposure.experiment}: the challenger failed (#{facts.error}), so the champion answered: " \
                      "#{facts.error_message}"
        { client_unique_id: exposure.loss_request_id, sentiment: "dislike", explanation: truncated(explanation),
          creator_unique_id: EXPERIMENT_CREATOR, creator_type: CREATOR_TYPE }
      end

      def service_call
        yield ::Coolhand.experiment_service
      rescue StandardError => e
        Squishling.config.logger&.warn("[Squishling] Coolhand experiment data was not sent (#{e.class})")
      end

      def truncated(explanation)
        explanation.length > MAX_EXPLANATION_LENGTH ? "#{explanation[0, MAX_EXPLANATION_LENGTH - 1]}…" : explanation
      end

      def rejection_feedback(rejection, detail)
        explanation = "#{rejection.label}#{role_note(rejection)} output rejected (#{detail.source}): #{detail.message}"
        {
          client_unique_id: rejection.request_id,
          sentiment: "dislike",
          explanation: truncated(explanation),
          creator_unique_id: REPORTER,
          creator_type: CREATOR_TYPE
        }
      end

      # " judge" or " sample a" for a reply to a request that isn't one of the method's own escalation attempts.
      def role_note(rejection)
        return if rejection.role.nil?

        " #{[rejection.role, rejection.sample].compact.join(' ')}"
      end

      def send_in_background(&work)
        self.class.feedback_runner.call(-> { deliver(&work) })
      rescue ThreadError => e
        # No thread to send from: telemetry must not replace the InvalidOutputError the call is about to raise.
        warn_not_sent(e)
      end

      def deliver
        yield
      rescue StandardError => e
        warn_not_sent(e)
      end

      def create_feedbacks(feedbacks)
        service = ::Coolhand.feedback_service
        feedbacks.each { |feedback| service.create_feedback(feedback) }
      end

      def warn_not_sent(error)
        Squishling.config.logger&.warn("[Squishling] Coolhand feedback was not sent (#{error.class})")
      end

      # The squished method, marked "(rescue)" when squish! handed it to the LLM. Not the purpose text, which can be
      # a proc that differs per call.
      def description(call)
        return "#{call.label} (apprentice)" if call.apprentice

        call.handed_off ? "#{call.label} (rescue)" : call.label
      end

      # Coolhand rejects, and drops the whole log for, a key over the limit, with surrounding whitespace, or with
      # a leading, trailing or doubled "/".
      def declarable?(key)
        key.length <= MAX_KEY_LENGTH && key == key.strip && !key.start_with?("/") && !key.end_with?("/") &&
          !key.include?("//")
      end

      def role_key(call)
        case call.role
        when :sample then "sample:#{call.sample}"
        when :judge then "judge"
        else "squish:L#{call.attempt}"
        end
      end

      def role_name(call)
        role_key(call).tr(":", " ")
      end
    end
  end
end
