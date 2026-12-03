# frozen_string_literal: true

module Squishling
  class Experiment
    # What an experiment tells once per process: that its window closed (a log warning, the outer-loop agent's
    # experiment_ended, and, with squawk_on_end: true, one squawk report), and the setup warnings a call can't fix (a
    # split_by that gave nil, a squish! argument that overrides everything the challenger changes). A fleet sends one
    # per process, so whatever receives them dedupes on the experiment and its fingerprint.
    module Notices
      LOCK = Mutex.new
      private_constant :LOCK

      module_function

      # Tells, once per process, that the experiment's window has closed: every call now gets the champion.
      def ended(experiment, definition)
        key = experiment.key(definition.label)
        return unless first?(:ended, key, experiment.fingerprint)

        ends_at = experiment.ends_at
        Squishling.config.logger&.warn(
          "[Squishling] #{key}: the experiment ended at #{ends_at.getutc.iso8601}, so every call gets the champion; " \
          "make the winner the method's declaration and delete the experiment"
        )
        ending = OuterLoopAgent::ExperimentEnd.new(experiment: key, name: experiment.name, label: definition.label,
          fingerprint: experiment.fingerprint, ends_at:, noticed_at: Time.now.utc)
        OuterLoopAgent.experiment_ended(ending)
        squawk(definition, ending) if experiment.squawk_on_end
      end

      # Logs, once per process per revision, that the outer-loop agent says the experiment no longer runs (its backend
      # concluded or cancelled it): every call gets the champion until the window ends.
      def stopped(experiment, definition)
        key = experiment.key(definition.label)
        return unless first?(:stopped, key, experiment.fingerprint)

        Squishling.config.logger&.warn(
          "[Squishling] #{key}: the outer-loop agent says the experiment was concluded or cancelled, so every call " \
          "gets the champion; make the winner the method's declaration and delete the experiment"
        )
      end

      # Logs a warning once per process per experiment and kind. Returns nil.
      def warn_once(kind, key, message)
        return unless first?(kind, key)

        Squishling.config.logger&.warn("[Squishling] #{key}: #{message}")
        nil
      end

      # Forgets what was told. For specs; not public API.
      def reset! # :nodoc:
        LOCK.synchronize { @told = {} }
      end

      # The end of the window as a squawk report (and an outer-loop agent's report): final, with no output.
      def squawk(definition, ending)
        metadata = { label: definition.label, experiment: ending.experiment, fingerprint: ending.fingerprint,
                     experiment_ended: ending.ends_at, final: true }
        Squawk.sinks(definition).each { |sink| Squawk.call(sink, output: nil, metadata:, error: nil) }
      end
      private_class_method :squawk

      # Marked before anything is told, so a hook that raises isn't told again.
      def first?(*what)
        LOCK.synchronize do
          @told ||= {}
          next false if @told.key?(what)

          @told[what] = true
        end
      end
      private_class_method :first?
    end
  end
end
