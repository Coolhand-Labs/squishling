# frozen_string_literal: true

module Squishling
  module OuterLoopAgents
    # Declares each request's workload and template to Coolhand (Coolhand.with_context), so Coolhand files the logged
    # call under them instead of matching it to a template. The workload is the squished method ("Class#method",
    # described as that, plus "(rescue)" when squish! handed the call over); the template is the call's place in it:
    # "Class#method/squish:L2" (an escalation attempt), "/sample:a", or "/judge". The model isn't in the key: it's on
    # the log, and the place is the stable identity. With coolhand 0.12.0+ (Coolhand.with_context(client_unique_id:)),
    # each log also carries the request's id (OuterLoopAgent::Call#request_id), and an apprentice's review (see
    # Apprentice) is sent as feedback on the request that produced the LLM's result (the hardened result as the revised
    # output when they differ) and, with Coolhand.experiment_service, as a shadow test's exposure (see
    # CoolhandExperiments#shadow_exposure); report_baseline_output: false keeps the hardened result out of both. Each
    # message of a rejected response (see #invalid_output) is sent as disliking feedback on its request too. Under an
    # experiment (see Experiment), each log is tagged with the experiment, arm, and fingerprint (with a coolhand gem
    # whose with_context takes experiment:), each exposure and the experiment's registration go to
    # Coolhand.experiment_service (when the gem has one), and a challenger that reverted is sent as disliking feedback
    # on its last request. An apprentice's shadow requests are tagged the same way, as "Class#method:apprentice" on the
    # "apprentice" arm (see Definition#apprentice_tags). Every feedback Squishling sends is marked creator_type:
    # "agent", so Coolhand doesn't count it as a person's verdict, except what a person did with an apprentice call
    # (Squishling.record_outcome, see CoolhandOutcomes), which is theirs. Used automatically when the coolhand gem is
    # loaded and configured (see OuterLoopAgent.resolve). See docs/coolhand.md.
    class Coolhand
      include CoolhandOutcomes
      include CoolhandExperiments

      REPORTER = "squishling"

      # Coolhand rejects keys longer than this.
      MAX_KEY_LENGTH = 255

      # Coolhand's rule for a key (Coolhand::DeclaredContext): no control or invisible characters, no whitespace at
      # either end, and no leading, trailing or doubled "/".
      KEY_FORMAT = %r{
        \A(?!/)(?!.*//)
        [^\p{Cntrl}\p{Cf}[:space:]]
        (?:[^\p{Cntrl}\p{Cf}]*[^\p{Cntrl}\p{Cf}[:space:]])?
        (?<!/)\z
      }x
      private_constant :KEY_FORMAT

      # A feedback's explanation is cut to this, since a validate: message can interpolate a long value.
      MAX_EXPLANATION_LENGTH = 1_000

      # How many batches of feedback (rejections, outcomes) can wait to be sent at once; one beyond that is dropped and
      # logged.
      MAX_PENDING_FEEDBACK = 100

      # Marks Squishling's feedback as an agent's, not a person's (a person's outcome aside, see CoolhandOutcomes).
      CREATOR_TYPE = "agent"
      # Who sends the feedback for a challenger that reverted (counted by Coolhand from the exposure, not again here).
      EXPERIMENT_CREATOR = "squishling-experiment"

      # What Coolhand takes as an experiment key ("Class#method/name"): a letter or digit first, then letters, digits,
      # and _.:#/?!- (at most MAX_KEY_LENGTH). An operator method (`+`, `[]`) or an anonymous class can't be in one.
      EXPERIMENT_KEY = %r{\A[A-Za-z0-9][A-Za-z0-9_.:#/?!-]*\z}

      FEEDBACK_LOCK = Mutex.new
      EXPERIMENTS_LOCK = Mutex.new
      WARNED_LOCK = Mutex.new
      private_constant :FEEDBACK_LOCK, :EXPERIMENTS_LOCK, :WARNED_LOCK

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

      # Forgets which experiments this process registered, and what it warned about. For tests.
      def self.reset_experiments!
        EXPERIMENTS_LOCK.synchronize { @registered = {} }
        WARNED_LOCK.synchronize { @warned = {} }
        ExperimentStatus.reset!
      end

      # Whether Coolhand can take the experiment key (see EXPERIMENT_KEY).
      def self.experiment_key?(key)
        key.length <= MAX_KEY_LENGTH && key.match?(EXPERIMENT_KEY)
      end

      # Logs the message once per process for what (a Symbol, or [Symbol, detail]).
      def self.warn_once(what, message)
        first = WARNED_LOCK.synchronize do
          @warned ||= {}
          @warned.key?(what) ? false : (@warned[what] = true)
        end
        Squishling.config.logger&.warn("[Squishling] #{message}") if first
      end

      # The one background worker behind every Coolhand outer-loop agent's feedback (OuterLoopAgent.resolve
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
      def self.reset_feedback_runner! = FEEDBACK_LOCK.synchronize { @feedback_runner = nil }

      def self.load_library
        require "coolhand"
      end
      private_class_method :load_library

      # The options of `config.outer_loop_agent = { type: :coolhand, ... }`.
      OPTIONS = %i[raise_errors].freeze

      # Raises ConfigurationError when the coolhand gem is missing or too old to declare workloads. raise_errors: true
      # (for development) makes the failures this agent would otherwise log raise instead; Configuration checks, when
      # it is assigned, that the gem can do everything Squishling sends it (see .check_features!).
      def initialize(raise_errors: false)
        @raise_errors = raise_errors
        # Required unless the gem is already loaded: Coolhand::VERSION alone (what a gem installed from a path or git
        # loads through its gemspec) isn't the gem.
        self.class.send(:load_library) unless defined?(::Coolhand) && ::Coolhand.respond_to?(:with_context)
        unless ::Coolhand.respond_to?(:with_context)
          raise ConfigurationError, "outer_loop_agent :coolhand needs a coolhand gem version with " \
                                    "Coolhand.with_context (declared workloads); upgrade the coolhand gem"
        end
      rescue LoadError
        raise ConfigurationError,
          "outer_loop_agent :coolhand needs the coolhand gem; add `gem \"coolhand\"` to your Gemfile"
      end

      # What the installed coolhand gem can't do of what Squishling sends it, as descriptions (empty when it can do
      # everything).
      def self.missing_features
        {
          "Coolhand configured and enabled (an api_key set, enabled not false)" => available?,
          "request ids on logs (Coolhand.with_context(client_unique_id:), coolhand 0.12+)" => client_ids?,
          "experiment tags on logs (Coolhand.with_context(experiment_key:, arm:, fingerprint:))" => experiment_tags?,
          "feedback (Coolhand.feedback_service)" => ::Coolhand.respond_to?(:feedback_service),
          "experiment events (Coolhand.experiment_service)" => experiment_service?,
          "experiment status (experiment_service.experiment_status, coolhand 0.14+)" => ExperimentStatus.supported?
        }.reject { |_, supported| supported }.keys
      end

      # Raises ConfigurationError naming what the installed gem can't do of what Squishling sends it. Run once, when
      # `outer_loop_agent = { type: :coolhand, raise_errors: true }` is assigned (not on each request, so turning
      # Coolhand off later doesn't fail calls).
      def self.check_features!
        missing = missing_features
        return if missing.empty?

        raise ConfigurationError, "outer_loop_agent :coolhand with raise_errors: true needs a coolhand gem that does " \
                                  "everything Squishling sends it; it can't do: #{missing.join('; ')}. Upgrade (or " \
                                  "configure) the coolhand gem, or leave raise_errors off to skip what it can't do"
      end

      # Coolhand is telemetry: nothing it does may break or change a call. A Coolhand.with_context that raises before
      # the request starts (an older gem, an argument it refuses) is logged once and the request made without it; one
      # that raises after the request finished is logged and the response kept. Only the request's own error
      # propagates.
      def around(call, &)
        declared = declaration(call)
        return yield if declared.empty?

        with_declaration(declared, &)
      end

      # Sends an apprentice's review (see Apprentice::Review) as a shadow test's paired exposure (see
      # CoolhandExperiments#shadow_exposure), and as feedback on the request that produced the LLM's result, found by
      # its client id: liked when it matched the hardened result, otherwise disliked with the hardened result as the
      # revised output (unless report_baseline_output: false withheld it). No feedback is sent without such a request
      # (the LLM failed), without a verdict (compare: raised), or with a coolhand gem that can't tag logs with client
      # ids. It is sent right away, from the shadow run's job, with no Coolhand.flush (which waits on every queued log
      # and can't confirm delivery). Coolhand 0.13+ makes feedback that names a client_unique_id wait for that request's
      # own log when it was queued in this process, and skips it if that log failed; on 0.12 the feedback can arrive
      # before its log, and attaching it then is up to the Coolhand server, which matches the two by client_unique_id.
      # Coolhand's feedback call returns nil on a failure instead of raising, and nothing here retries it.
      def apprentice(review)
        shadow_exposure(review)
        failsafe("feedback") { send_review(review) }
      end

      def send_review(review)
        return if review.request_id.nil? || review.match.nil?
        return unless self.class.client_ids? && ::Coolhand.respond_to?(:feedback_service)

        revised, oversized = ExperimentPayloads.revision(review)
        ::Coolhand.feedback_service.create_feedback({
          client_unique_id: review.request_id,
          sentiment: review.match ? "like" : "dislike",
          explanation: "#{review.label}'s Ruby implementation " \
                       "#{review.match ? 'returned the same result' : 'returned the revised output'}" \
                       "#{', too large to include' if oversized} (Squishling apprentice)",
          creator_unique_id: REPORTER,
          creator_type: CREATOR_TYPE,
          revised_output: revised
        }.compact)
      end
      private :send_review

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
        failsafe("feedback") { send_rejection(rejection) }
      end

      def send_rejection(rejection)
        return if rejection.request_id.nil? || !Squishling.config.coolhand_rejection_feedback
        return unless self.class.client_ids? && ::Coolhand.respond_to?(:feedback_service)

        feedbacks = rejection.errors.reject { |detail| detail.source == :squishling }.map do |detail|
          rejection_feedback(rejection, detail)
        end
        return if feedbacks.empty?

        send_in_background { create_feedbacks(feedbacks) }
      end
      private :send_rejection

      private

      # What Coolhand.with_context is given for the request: its workload and template, when Coolhand can take their
      # keys, and the request id and experiment tags either way (empty when there is nothing to declare).
      def declaration(call)
        workload = call.label
        template = "#{workload}/#{role_key(call)}"
        declared = if declarable?(workload) && declarable?(template)
          {
            reporter: REPORTER,
            workload: { key: workload, name: workload, description: description(call) },
            template: { key: template, name: "#{workload} · #{role_name(call)}" }
          }
        else
          {}
        end
        declared[:client_unique_id] = call.request_id if call.request_id && self.class.client_ids?
        declared.merge!(experiment_tags(call))
      end

      # The gem's error is caught first and the request made after, outside the rescue, so a request error raised then
      # doesn't get the gem's error as its cause.
      def with_declaration(declared, &request)
        run = DeclaredRequest.new(request)
        gem_error = declare(declared, run)
        if gem_error
          run.recover(gem_error) { |error| @raise_errors ? raise(error) : warn_context("raised #{error.class}") }
        else
          warn_context("didn't run the request") if run.pending?
          run.finish
        end
      end

      def declare(declared, run)
        ::Coolhand.with_context(**declared) { run.call }
        nil
      rescue StandardError => e
        e
      end

      def warn_context(what)
        raise ConfigurationError, "Coolhand.with_context #{what} (raise_errors: true)" if @raise_errors

        self.class.warn_once([:context, what], "Coolhand.with_context #{what}, so requests are made (or kept) " \
                                               "without Coolhand's declaration")
      end

      # Runs the block, logging (by class) what it raises instead of raising it: what this agent sends Coolhand never
      # reaches the call.
      # With raise_errors: true, it is raised instead, except on the background worker (background: true), where no
      # caller is left to raise to: there it is logged as an error.
      def failsafe(what, background: false)
        yield
      rescue StandardError => e
        raise if @raise_errors && !background

        Squishling.config.logger&.public_send(@raise_errors ? :error : :warn,
          "[Squishling] Coolhand #{what} was not sent (#{e.class})")
        nil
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

      # Runs the work on the background worker. Its failures there are logged; one here (no thread to send from) goes
      # to the caller's failsafe.
      def send_in_background(&work)
        self.class.feedback_runner.call(-> { failsafe("feedback", background: true, &work) })
      end

      def create_feedbacks(feedbacks)
        service = ::Coolhand.feedback_service
        feedbacks.each { |feedback| service.create_feedback(feedback) }
      end

      # The squished method, marked "(rescue)" when squish! handed it to the LLM. Not the purpose text, which can be
      # a proc that differs per call.
      def description(call)
        return "#{call.label} (apprentice)" if call.apprentice

        call.handed_off ? "#{call.label} (rescue)" : call.label
      end

      # Coolhand.with_context raises for a key that breaks its rule; checking first keeps the request id and experiment
      # tags on the log, without the failsafe's warning (or a raise under raise_errors:). A key whose encoding is
      # broken, or can't be matched, isn't valid either.
      def declarable?(key)
        key.length <= MAX_KEY_LENGTH && KEY_FORMAT.match?(key)
      rescue ArgumentError, EncodingError
        false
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
