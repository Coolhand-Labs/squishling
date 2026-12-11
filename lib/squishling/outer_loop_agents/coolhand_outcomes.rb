# frozen_string_literal: true

module Squishling
  module OuterLoopAgents
    # What a person did with an apprentice call (Squishling.record_outcome), sent to Coolhand as feedback from them on
    # the shadow request it names (or the call, by its id): the answer they chose as the revised output and, when the
    # app passed it, the apprentice's result as the original output. Coolhand's comparison of the apprentice and the
    # Ruby trusts a person's action only when the feedback carries the answer they chose. See docs/apprentice.md.
    module CoolhandOutcomes
      # Marks the feedback as a person's, which Coolhand counts as a verdict (the rest of Squishling's is an agent's).
      HUMAN_CREATOR_TYPE = "human"

      # Sends the outcome (see OuterLoopAgent::Outcome) on the request it names or, for a call_id, under that id alone,
      # which the Coolhand server resolves to the apprentice's accepted request. There is no sentiment: which side the
      # choice matched is for Coolhand to work out from the two outputs. Nothing is sent with a coolhand gem that can't
      # tag logs with client ids. It goes from the background worker (see Coolhand#invalid_output), so the person's own
      # request never waits on Coolhand, and a failure is logged, never raised.
      def outcome(outcome)
        failsafe("feedback") { send_outcome(outcome) }
      end

      private

      def send_outcome(outcome)
        return unless self.class.client_ids? && ::Coolhand.respond_to?(:feedback_service)

        send_in_background { create_feedbacks([outcome_feedback(outcome)]) }
      end

      def outcome_feedback(outcome)
        feedback = {
          client_unique_id: outcome.request_id || outcome.call_id,
          explanation: "A person chose this answer (Squishling apprentice outcome)",
          revised_output: JSON.generate(outcome.chosen),
          creator_type: HUMAN_CREATOR_TYPE
        }
        feedback[:original_output] = JSON.generate(outcome.apprentice) unless outcome.apprentice.nil?
        feedback[:creator_unique_id] = outcome.person if outcome.person
        feedback
      end
    end
  end
end
