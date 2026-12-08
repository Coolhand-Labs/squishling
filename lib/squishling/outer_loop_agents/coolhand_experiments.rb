# frozen_string_literal: true

module Squishling
  module OuterLoopAgents
    # The Coolhand outer-loop agent's side of experiments (see Experiment): the tags on each log, the registration and
    # exposures it sends Coolhand.experiment_service, the end of a window, and the loss feedback for a challenger that
    # reverted. Everything is feature-detected on the coolhand gem and failsafe: what it can't send is logged, never
    # raised. Included in Coolhand.
    module CoolhandExperiments
      # Sends an experiment's exposure (see OuterLoopAgent::Exposure) to Coolhand.experiment_service, after the
      # experiment's registration the first time this process sees it at this fingerprint and traffic_percent; and, when
      # the challenger reverted, a disliking feedback with the error's message on the challenger's last request (unless
      # config.coolhand_rejection_feedback is false). Coolhand counts the loss once, from the exposure's reverted.
      # The service is asked on the call's thread (the gem queues what it sends); the feedback goes from the background
      # worker. An experiment whose key Coolhand can't take sends no exposure (logged once). Failures are logged, never
      # raised.
      def experiment(exposure)
        failsafe("experiment data") { send_exposure(exposure) } if service_for?(exposure.experiment)
        failsafe("feedback") do
          feedback = loss_feedback(exposure)
          send_in_background { create_feedbacks([feedback]) } if feedback
        end
      end

      # Tells Coolhand.experiment_service, once per process, that the experiment's window has closed.
      def experiment_ended(ending)
        return unless service_for?(ending.experiment)

        failsafe("experiment data") { ::Coolhand.experiment_service.ended(ExperimentPayloads.ending(ending)) }
      end

      # Whether Coolhand still has the experiment running at this fingerprint: false once Coolhand has marked it, or
      # this revision, concluded or cancelled (see Coolhand::ExperimentStatus, which never makes the call wait). True
      # with a gem that can't say (no experiment_status), for a key Coolhand can't take, and when it has no answer.
      def experiment_running?(key, fingerprint)
        # What fails here, on the call's thread (the gem's experiment_service, a worker that can't start), is logged and
        # answers nil (running); the fetch itself fails on the worker.
        failsafe("experiment status check") do
          next true unless Coolhand::ExperimentStatus.supported? && sendable?(key)

          Coolhand::ExperimentStatus.running?(key, fingerprint) do |&fetch|
            failsafe("experiment status check", background: true, &fetch)
          end
        end
      end

      private

      def send_exposure(exposure)
        service = ::Coolhand.experiment_service
        revision = [exposure.experiment, exposure.fingerprint, exposure.traffic_percent]
        unless self.class.registered?(*revision)
          service.register(ExperimentPayloads.registration(exposure))
          self.class.registered!(*revision)
        end
        service.expose(ExperimentPayloads.exposure(exposure, messages: Squishling.config.coolhand_rejection_feedback))
      end

      # Whether the experiment goes to Coolhand.experiment_service: the gem has one, and Coolhand can take the key.
      def service_for?(key)
        self.class.experiment_service? && sendable?(key)
      end

      # Whether Coolhand can take the experiment key; one it can't is logged once, and its data isn't sent.
      def sendable?(key)
        return true if self.class.experiment_key?(key)

        problem = "Coolhand can't take the experiment key #{key.inspect} (a key starts with a letter or digit, has " \
                  "only letters, digits and _.:#/?!-, and is at most #{Coolhand::MAX_KEY_LENGTH} characters)"
        raise ConfigurationError, "#{problem} (raise_errors: true)" if @raise_errors

        self.class.warn_once([:key, key], "#{problem}, so its logs aren't tagged and its exposures aren't sent; the " \
                                          "experiment (or apprentice) still runs")
        false
      end

      def experiment_tags(call)
        return {} unless call.experiment && self.class.experiment_tags? && sendable?(call.experiment)

        { experiment_key: call.experiment, arm: call.arm.to_s, fingerprint: call.fingerprint }
      end

      def loss_feedback(exposure)
        facts = exposure.facts
        return unless facts.reverted && exposure.loss_request_id && Squishling.config.coolhand_rejection_feedback
        return unless self.class.client_ids? && ::Coolhand.respond_to?(:feedback_service)

        explanation = "#{exposure.experiment}: the challenger failed (#{facts.error}), so the champion answered: " \
                      "#{facts.error_message}"
        { client_unique_id: exposure.loss_request_id, sentiment: "dislike", explanation: truncated(explanation),
          creator_unique_id: Coolhand::EXPERIMENT_CREATOR, creator_type: Coolhand::CREATOR_TYPE }
      end
    end
  end
end
