# frozen_string_literal: true

module Squishling
  # Decides, per call, whether a squished method runs its implementation or the LLM.
  module Router
    # One squished call in progress. `phase` is :routing (deciding, e.g. running squish_when), :ruby (running
    # the implementation), or :llm (on the LLM path, including any fallback); `handed_off` records that squish!
    # already sent it to the LLM. supplied is the CallId::Handle that gave this call its id (see CallId), or nil. trial
    # is the call's Experiment::Trial when an experiment assigned it, which gives it its id. rejected is the
    # InvalidOutputError an inner call (a parent's implementation, reached through super) raised for a Hash the schema
    # rejected, which is this call's own rejected return when it comes out of the hardened path (see HardenedPath). The
    # first one is kept: a second inner rejection propagates as an ordinary error. answer is the Answer the latest
    # squish! gave back, nil when none did (see HardenedPath#accept).
    Frame = Struct.new(:receiver, :definition, :wrapper, :inputs, :phase, :handed_off, :supplied, :trial,
      :rejected, :answer) do
      def call_id = trial&.call_id || supplied&.call_id
    end

    # What squish! returned, and whether the squish_fallback supplied it. A return that is not that very object (results
    # are immutable, so the same object is the same answer) is the method's own work; a bare value of a non-object root
    # schema is compared the same way: a separate String, Array or Hash with equal contents counts as the method's own,
    # while an immediate (an Integer, true, nil) is the same object whenever it is equal.
    Answer = Struct.new(:value, :fallback)

    FRAMES_KEY = :__squishling_frames__

    class << self
      def dispatch(receiver, name, args, kwargs, impl, wrapper:, block: nil)
        if (frame = enclosing_frame(receiver, name, wrapper))
          return coerce_inner(frame, impl.call)
        end

        definition = receiver.class.squishling_definition(name)
        frame = Frame.new(receiver, definition, wrapper, definition.bind_arguments(args, kwargs), :routing, false,
          CallId.claim)
        frames.push(frame)
        begin
          # An experiment picks the arm, and which definition and implementation answer the call (see Experiment).
          frame.trial = Experiment::Trial.start(frame, outer_trial(frame), [args, kwargs, block])
          return route(frame, definition, impl, definition.firing_guard(receiver, frame.inputs)) unless frame.trial

          frame.trial.run(impl) { |arm, arm_impl, squish| route(frame, arm, arm_impl, squish) }
        ensure
          frames.pop
        end
      end

      # Runs the block as the LLM path of a call on this thread (an apprentice's shadow run, which may run on another
      # thread than the call): calls back into the method run its Ruby, and squish! is refused, as on the LLM path.
      def within(receiver, definition, inputs)
        frames.push(Frame.new(receiver, definition, nil, inputs, :llm, false))
        yield
      ensure
        frames.pop
      end

      def current_frame(receiver)
        frames.reverse_each.find { |frame| frame.receiver.equal?(receiver) }
      end

      # squish!: hand the call in progress on this receiver to the LLM, with this call's overrides.
      # failure is what the LLM is told about why (see FailureContext), when the hardened path's own check handed off.
      def hand_off(receiver, overrides, reason = "squish!", failure: nil)
        frame = current_frame(receiver)
        raise Error, "#{receiver.class}#squish! called outside a squished method" unless frame
        unless frame.phase == :ruby
          raise Error, "#{frame.definition.label}: squish! can only be called from the method's Ruby implementation, " \
                       "not from squish_when or while already on the LLM path (e.g. from squish_fallback)"
        end

        frame.handed_off = true
        frame.trial&.handing_off(overrides)
        definition = frame.definition.for_call(**overrides).with_hardened_failure(failure)
        frame.answer = nil # a squish! that raises leaves no answer, not the previous one
        fallback = false
        value = route_to_llm(frame, definition, reason) { fallback = true }
        frame.answer = Answer.new(value, fallback)
        value
      end

      private

      # Sends the call down one path: to the LLM when squish is truthy (the guard that routed it, see Guards), else
      # through the hardened path, on definition.
      # Called again on the champion when an experiment's challenger failed, so the frame starts over.
      def route(frame, definition, impl, squish)
        frame.definition = definition
        frame.phase = :routing
        frame.handed_off = false
        frame.rejected = nil
        frame.answer = nil
        return route_to_llm(frame, definition.guarded(squish), Guards.reason(squish)) if squish

        run_ruby(frame, definition, frame.receiver, impl)
      end

      # The trial of the call this one is nested in (recursion into the same method), whose arm it keeps.
      def outer_trial(frame)
        frames.reverse_each.find do |outer|
          !outer.equal?(frame) && outer.trial && outer.definition.label == frame.definition.label
        end&.trial
      end

      # The first squish_rescue declaration that matches the error gives the options of the hand-off.
      def rescue_overrides(definition, error)
        definition.klass.squishling_rescues.find { |declared| declared.match?(error) }.overrides_for(error)
      end

      # The coerce is in `else`, so the rescues never see its errors.
      def run_ruby(frame, definition, receiver, impl)
        frame.phase = :ruby
        started = Apprentice.clock
        value = impl.call
      rescue NotImplementedError => e
        stubbed(frame, definition, e)
      rescue InvalidOutputError => e
        rejected(frame, definition, receiver, e)
      rescue *definition.klass.squishling_rescues.flat_map(&:errors) => e
        rescued(frame, definition, receiver, e)
      else
        ruby_seconds = Apprentice.clock - started
        accepted(frame, definition, receiver, value).tap do |result|
          # The hardened path answered (not squish!, not a rescue), so an apprentice may run the LLM alongside it: once,
          # for the outermost call, not again for each call the method makes to itself.
          shadow(frame, definition, result, ruby_seconds)
        end
      end

      # After squish!, the error came from the LLM path (a fallback, a proc), not a missing implementation. Otherwise it
      # propagates unless it is the method's own stub (see Wrapper.stub?).
      def stubbed(frame, definition, error)
        raise error if frame.handed_off || !Wrapper.stub?(error)

        route_to_llm(frame, definition, "not implemented")
      end

      # Squishling's own errors are never rescued, but a parent's rejected return is this call's own (see HardenedPath).
      def rejected(frame, definition, receiver, error)
        raise error unless frame.rejected.equal?(error)

        HardenedPath.new(frame, definition).reject(error) { |reason, failure| hand_off(receiver, {}, reason, failure:) }
      end

      def rescued(frame, definition, receiver, error)
        raise error if frame.handed_off || unrescuable?(error)

        hand_off(receiver, rescue_overrides(definition, error), "squish_rescue #{error.class}")
      end

      # A declared StandardError also matches Squishling's own errors and the test helpers' (Testing::Error is not a
      # Squishling::Error, so no fallback can hide a test setup mistake); neither goes to the LLM.
      def unrescuable?(error)
        error.is_a?(Error) || (defined?(Testing::Error) && error.is_a?(Testing::Error))
      end

      # An inner call (`super`, or the method called from squish_when or a fallback) hands its value to user code
      # that may reshape it, so only a Hash is typed (for accessor access); the outermost return is validated in full.
      def coerce_inner(frame, value)
        value.is_a?(Hash) ? frame.definition.coerce(value) : value
      rescue InvalidOutputError => e
        frame.rejected ||= e
        raise
      end

      # The hardened path's return, typed and (under both_paths) checked by squish_validate too. A call squish! already
      # answered has been through both, unless the method returned something other than that answer (see
      # HardenedPath#accept). A rejected return is handed to the LLM, or raised, as HardenedPath decides.
      def accepted(frame, definition, receiver, value)
        HardenedPath.new(frame, definition).accept(value) { |reason, failure| hand_off(receiver, {}, reason, failure:) }
      end

      def route_to_llm(frame, definition, reason, &)
        log(definition, reason)
        previous = frame.phase
        frame.phase = :llm
        frame.trial&.reached_llm!
        inputs = definition.resolved_inputs(frame.inputs, frame.receiver)
        definition.invoke_llm(frame.receiver, inputs, call_id: frame.call_id, supplied: frame.supplied, &)
      ensure
        frame.phase = previous
      end

      # Hands a call the hardened path answered to its apprentice (see Apprentice), unless squish! answered it, or it is
      # nested in another call of the same method.
      def shadow(frame, definition, result, ruby_seconds)
        return if frame.handed_off || frame.trial || nested?(frame)

        Apprentice.shadow(frame, definition, result, ruby_seconds)
      end

      # Whether the call runs inside another call of the same method (recursion, on this instance or another).
      def nested?(frame)
        frames.any? do |outer|
          !outer.equal?(frame) && outer.definition.label == frame.definition.label
        end
      end

      # Thread#[] is fiber-local, so concurrent fibers don't share frames.
      def frames
        Thread.current[FRAMES_KEY] ||= []
      end

      # The call in progress that this one is part of, which runs its implementation without routing again:
      # a subclass override's `super` (entered through an ancestor's wrapper), or a call made while deciding or on
      # the LLM path (squish_when, squish_fallback, a purpose proc). Only recursion from the hardened path
      # itself is a new call, routed on its own.
      def enclosing_frame(receiver, name, wrapper)
        frame = frames.reverse_each.find do |candidate|
          candidate.receiver.equal?(receiver) && candidate.definition.name == name
        end
        frame unless frame.nil? || (frame.wrapper.equal?(wrapper) && frame.phase == :ruby)
      end

      def log(definition, reason)
        Squishling.config.logger&.debug("[Squishling] #{definition.label} -> LLM (#{reason})")
      end
    end
  end
end
