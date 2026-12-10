# frozen_string_literal: true

module Squishling
  module Testing
    # Tells the test adapter which request it is answering. An Adapter::Request carries no role, sample, or attempt, but
    # the OuterLoopAgent::Call that wraps it does, on the thread that makes the request: this outer-loop agent keeps it
    # where Adapter#complete can read it, and passes the request on to any outer-loop agent the app configured.
    class OuterLoopAgent
      KEY = :squishling_testing_call

      # The call being made on this thread, or nil outside a request.
      def self.current
        Thread.current[KEY]
      end

      attr_reader :previous

      def initialize(previous = nil)
        @previous = previous
      end

      def around(call, &)
        outer = Thread.current[KEY]
        Thread.current[KEY] = call
        @previous ? @previous.around(call, &) : yield
      ensure
        Thread.current[KEY] = outer
      end

      # An apprentice's review goes on to the app's outer-loop agent, when it takes them (see
      # Squishling::OuterLoopAgent.review).
      def apprentice(review)
        @previous.apprentice(review) if @previous.respond_to?(:apprentice)
      end

      # So does what a person did with an apprentice call (see Squishling::OuterLoopAgent.outcome).
      def outcome(outcome)
        @previous.outcome(outcome) if @previous.respond_to?(:outcome)
      end

      # So does a report, when the app's outer-loop agent defines one (see Squishling::OuterLoopAgent.reporter). It
      # takes the keywords that agent's report declares, so it claims report only when the app's agent has one:
      # this wrapper must never make an agent that doesn't take output look like one that does.
      def report(**payload)
        KeywordHook.call(@previous.method(:report), **payload)
      end

      def respond_to?(name, *)
        name == :report ? @previous.respond_to?(:report) : super
      end

      # So does a rejected reply (see Squishling::OuterLoopAgent.rejected).
      def invalid_output(rejection)
        @previous.invalid_output(rejection) if @previous.respond_to?(:invalid_output)
      end

      # So does an experiment's exposure (see Squishling::OuterLoopAgent.exposure).
      def experiment(exposure)
        @previous.experiment(exposure) if @previous.respond_to?(:experiment)
      end

      # So does the question of whether an experiment still runs (see Squishling::OuterLoopAgent.experiment_running?),
      # true when the app's outer-loop agent doesn't ask its backend.
      def experiment_running?(key, fingerprint)
        !@previous.respond_to?(:experiment_running?) || @previous.experiment_running?(key, fingerprint)
      end

      # So does the end of an experiment's window (see Squishling::OuterLoopAgent.experiment_ended).
      def experiment_ended(ending)
        @previous.experiment_ended(ending) if @previous.respond_to?(:experiment_ended)
      end
    end
  end
end
