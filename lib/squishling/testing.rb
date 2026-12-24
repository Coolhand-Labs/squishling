# frozen_string_literal: true

require "squishling"

require_relative "testing/errors"
require_relative "testing/reply"
require_relative "testing/script"
require_relative "testing/request"
require_relative "testing/outer_loop_agent"
require_relative "testing/adapter"
require_relative "testing/state"
require_relative "testing/apprentice_capture"
require_relative "testing/checks"
require_relative "testing/unread"
require_relative "testing/stubs"
require_relative "testing/direct"
require_relative "testing/fixtures"
require_relative "testing/helpers"
require_relative "testing/minitest"
require_relative "testing/rspec"

module Squishling
  # Test support, opt-in: `require "squishling/testing"` (it is not loaded with `require "squishling"`, and needs no
  # test framework). A scripted adapter answers in place of a provider and records what was sent to it, plus stubs
  # for the callers of squished methods, schema-driven fixtures, and assertions. See docs/testing.md and the
  # Squishling::Testing::Minitest and ::RSpec mixins.
  module Testing
    # Shadow runs a background runner hadn't finished within 5 seconds (see Apprentice.drain).
    PENDING = "apprentice shadow runs were still pending after 5 seconds; drain them (Squishling::Apprentice.drain) " \
              "before the test ends"
    # stub_result's value when it is not given, since false and nil are values too (a boolean or nullable schema).
    NOT_GIVEN = Object.new.freeze
    private_constant :PENDING, :NOT_GIVEN

    class << self
      # Makes the scripted Adapter the one every squished call goes through (also for steps that name another
      # adapter: the requests record which), and returns it. The block scripts it (see Script); #script adds to it
      # later.
      def install(adapter = Adapter.new)
        yield adapter.script if block_given?
        State.set(:outer_loop_agent, OuterLoopAgent.new(chained_outer_loop_agent(Squishling.config.outer_loop_agent)))
        route_all_to(adapter)
        adapter
      end

      # Any request that reaches the provider seam raises ProviderCallError, naming the squished method. Call it in a
      # suite-wide before hook: a test that forgot to script its calls then fails at the call, not far from it.
      def forbid_provider_calls!
        route_all_to(ForbiddenAdapter.new)
      end

      # Runs the block with provider calls forbidden and returns the calls (the squished methods' labels) that tried
      # to reach the provider, even if the block rescued the error. The adapter is put back afterwards.
      def no_llm_call
        config = Squishling.config
        previous = [config.adapter, config.adapter_override]
        guard = ForbiddenAdapter.new
        config.adapter = config.adapter_override = guard
        begin
          yield
        rescue ProviderCallError
          nil
        ensure
          config.adapter, config.adapter_override = previous
        end
        guard.attempts
      end

      # Adds text the Ruby path has never seen to a String input of recorded calls and reports the copies it still
      # answered (see Unread). method:, receiver:, lines: and sentences: are optional.
      def unread(klass, calls, field:, **)
        Unread.check(klass, calls, field:, **)
      end

      # See Stubs.result: Klass.call returns a real, schema-validated result of the method's type.
      def stub_result(klass, attrs = NOT_GIVEN, method: :call, squished: true, **more, &)
        Stubs.result(klass, Schema.jsonify(stubbed_value(attrs, more)), method:, squished:, &)
      end

      # The value a stub returns: keywords alone, a Hash with keywords added, or any one value (false and nil included).
      def stubbed_value(attrs, more)
        return more if attrs.equal?(NOT_GIVEN)
        return attrs if more.empty?
        return attrs.merge(more) if attrs.is_a?(Hash)

        raise ArgumentError, "stub_result takes one value, or a Hash and keywords, not #{attrs.class} and keywords"
      end

      # See Stubs.error: Klass.call raises the real error class with realistic attributes.
      def stub_error(klass, kind, **, &)
        Stubs.error(klass, kind, **, &)
      end

      # The messages squish_validate and the schema reject this reply with. See Direct.
      def validate(klass, reply, **inputs)
        Direct.validate(klass, reply, **inputs)
      end

      def fallback_for(klass, error, **inputs)
        Direct.fallback_for(klass, error, **inputs)
      end

      def preview(klass, **inputs)
        Direct.preview(klass, **inputs)
      end

      def valid_reply_for(source, **overrides)
        Fixtures.valid_reply_for(source, **overrides)
      end

      def invalid_reply_for(source, **)
        Fixtures.invalid_reply_for(source, **)
      end

      # A recorder to assign as config.squawk (or give to with_squawk): every attempt's output, error and metadata.
      def capture_squawk
        SquawkCapture.new
      end

      # Runs the block with the capture as config.squawk, and puts the previous hook back. A squawk set on a class or
      # a method still takes precedence over the configured one.
      def with_squawk(capture = capture_squawk)
        config = Squishling.config
        previous = config.squawk
        config.squawk = capture
        yield capture
        capture
      ensure
        config.squawk = previous
      end

      # Turns apprentice mode off (config.apprentice_enabled = false) until Testing.reset! puts it back, so the tests
      # of a class that runs the LLM alongside its Ruby need no script for the shadow runs. Call it in a suite-wide
      # before hook; with_apprentice turns it back on for the tests about apprentice mode.
      def disable_apprentice!
        State.set(:apprentice_enabled, false)
      end

      # Runs the block with apprentice mode off, and puts the previous setting back.
      def without_apprentice
        config = Squishling.config
        previous = config.apprentice_enabled
        config.apprentice_enabled = false
        yield
      ensure
        config.apprentice_enabled = previous
      end

      # A recorder of apprentice reports, to give to with_apprentice.
      def capture_apprentice
        ApprenticeCapture.new
      end

      # Runs the block with apprentice mode on (even after disable_apprentice!), recording every shadow run's report in
      # the capture, after the report hook the class declares (if any). Waits for runs still pending on a background
      # runner (see Apprentice.drain; a runner without drain isn't waited on) before it returns the capture, then puts
      # the previous settings back.
      def with_apprentice(capture = capture_apprentice)
        config = Squishling.config
        previous = [config.apprentice_listener, config.apprentice_enabled]
        config.apprentice_listener = capture
        config.apprentice_enabled = true
        yield capture
        raise SetupError, PENDING unless Squishling::Apprentice.drain(timeout: 5)

        capture
      ensure
        config.apprentice_listener, config.apprentice_enabled = previous
      end

      # Runs the block with every call of the class's experiment (by its name) on the challenger, whatever its window or
      # traffic_percent say, and returns the block's value. Experiments are off under Testing otherwise (see #install).
      def with_challenger(klass, experiment, &)
        Squishling::Experiment.forcing(klass, experiment_name(klass, experiment), :challenger, &)
      end

      # Runs the block with every call of the class's experiment on the champion, tagged as the champion's.
      def with_champion(klass, experiment, &)
        Squishling::Experiment.forcing(klass, experiment_name(klass, experiment), :champion, &)
      end

      # Puts back what the helpers changed (the adapter, outer-loop agent, and apprentice_enabled) and clears the stubs,
      # after waiting for any apprentice shadow runs still pending on a background runner (see Apprentice.drain). The
      # mixins do this after every test; call it yourself with a custom setup.
      def reset!
        # Raises a background run's UnscriptedRequestError, failing the test.
        drained = Squishling::Apprentice.drain(timeout: 5)
      rescue StandardError
        restore
        raise
      else
        return restore if drained

        # Runs still pending would reach a real adapter put back under them: they get one that refuses instead, until a
        # later reset! finds them done.
        Stubs.clear!
        forbid_provider_calls!
        raise SetupError, PENDING
      end

      private

      def restore
        Stubs.clear!
        State.restore!
      end

      # The adapter for every request: the default, and the one a step names with adapter:. Experiments are turned off
      # too (config.experiments_enabled), so a test gets the champion unless it asks for an arm (#with_challenger).
      def route_all_to(adapter)
        State.set(:adapter, adapter)
        State.set(:adapter_override, adapter)
        State.set(:experiments_enabled, false)
      end

      def experiment_name(klass, name)
        known = klass.respond_to?(:squishling_experiments) ? klass.squishling_experiments.values.map(&:name) : []
        return name.to_sym if known.include?(name.to_sym)

        raise SetupError, "#{klass} has no experiment #{name.inspect} (it declares " \
                          "#{known.empty? ? 'none' : known.map(&:inspect).join(', ')})"
      end

      # An outer-loop agent the app configured itself (an object, :coolhand, or { type: :coolhand, ... }) is kept in the
      # chain; the default Coolhand auto-detection, and our own outer-loop agent from an earlier install, are not.
      def chained_outer_loop_agent(agent)
        return agent.previous if agent.is_a?(OuterLoopAgent)
        return Squishling::OuterLoopAgent.resolve(agent) if agent.is_a?(Symbol) || agent.is_a?(Hash)

        agent if agent.respond_to?(:around)
      end
    end
  end
end
