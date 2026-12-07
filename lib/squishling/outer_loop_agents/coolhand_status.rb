# frozen_string_literal: true

module Squishling
  module OuterLoopAgents
    class Coolhand
      # Whether Coolhand still has an experiment running, as Coolhand.experiment_service.experiment_status says
      # (coolhand 0.14+): the experiment, or the revision at this fingerprint, concluded or cancelled stops it.
      #
      # A call never waits on Coolhand: it gets the last answer this process has (running until there is one), and a
      # missing or stale answer is fetched on a background worker, so a verdict takes effect within about REFRESH
      # seconds (plus the gem's own cache of the answer). No answer (an unknown key, an error, an older server) leaves
      # the experiment running: an experiment Coolhand hasn't heard of yet is registered by its first exposure, so
      # reading "unknown" as "stopped" would keep it from ever starting. Process-wide, mutex-guarded. The worker is an
      # Apprentice::ThreadRunner, so a process that exits while a fetch is pending waits for it (a few seconds at most).
      #
      # A concluded or cancelled experiment key stays stopped for every revision: a new test needs a new experiment
      # name.
      module ExperimentStatus
        # How long an answer is used before it is fetched again, in seconds.
        REFRESH = 30
        ENDED = %w[concluded cancelled].freeze
        # How many fetches can wait for the worker at once; one beyond that is dropped and tried again after REFRESH.
        MAX_PENDING = 20

        LOCK = Mutex.new
        private_constant :LOCK

        module_function

        # Whether the coolhand gem can say if Coolhand still has an experiment running
        # (Coolhand.experiment_service.experiment_status, coolhand 0.14+).
        def supported?
          ::Coolhand.respond_to?(:experiment_service) && ::Coolhand.experiment_service.respond_to?(:experiment_status)
        end

        # Whether the experiment still runs at this fingerprint, from the last answer (true with none), fetching a
        # fresh one in the background when it is missing or stale. failsafe runs the fetch (see Coolhand#failsafe).
        def running?(key, fingerprint, &failsafe)
          entry = LOCK.synchronize { (@entries ||= {})[key] ||= { status: nil, fetched_at: nil, fetching_since: nil } }
          refresh(key, entry, failsafe) if due?(entry)
          verdict(LOCK.synchronize { entry[:status] }, fingerprint)
        end

        # Whether status (an experiment_status answer, or nil) lets the revision at fingerprint run.
        def verdict(status, fingerprint)
          return true unless status.is_a?(Hash)
          return false if ENDED.include?(field(status, :status).to_s)

          revision = Array(field(status, :revisions)).find { |each| field(each, :fingerprint) == fingerprint }
          !(revision && ENDED.include?(field(revision, :status).to_s))
        end

        # Waits for the fetches queued so far, for up to timeout seconds. For tests.
        def drain(timeout: nil)
          runner = LOCK.synchronize { @runner }
          runner.nil? || runner.drain(timeout:)
        end

        # Forgets every answer (the worker stays, drained). For tests.
        def reset!
          LOCK.synchronize { @entries = {} }
        end

        # Drops the worker, so the next fetch starts a fresh one. For tests, when a spec left it stuck or needs a new
        # one.
        def reset_runner!
          LOCK.synchronize { @runner = nil }
        end

        def due?(entry)
          LOCK.synchronize do
            now = Apprentice.clock
            fetching = entry[:fetching_since] && now - entry[:fetching_since] < REFRESH
            fresh = entry[:fetched_at] && now - entry[:fetched_at] < REFRESH
            next false if fetching || fresh

            entry[:fetching_since] = now
          end
        end
        private_class_method :due?

        # A fetch the worker can't queue isn't retried until fetching_since expires, so a busy worker doesn't make every
        # call try (and log) again.
        def refresh(key, entry, failsafe)
          runner.call(-> { fetch(key, entry, failsafe) })
        end
        private_class_method :refresh

        # No answer (an error, a timeout) never replaces one: an experiment Coolhand has ended stays stopped through an
        # outage, since Coolhand doesn't reopen an ended test.
        def fetch(key, entry, failsafe)
          status = failsafe.call { ::Coolhand.experiment_service.experiment_status(key) }
          LOCK.synchronize do
            entry[:status] = status unless status.nil?
            entry[:fetched_at] = Apprentice.clock
            entry[:fetching_since] = nil
          end
        end
        private_class_method :fetch

        def runner
          LOCK.synchronize do
            @runner ||= Apprentice::ThreadRunner.new(size: 1, max_queue: MAX_PENDING,
              name: "Coolhand experiment status")
          end
        end
        private_class_method :runner

        # A field of the gem's answer, Symbol-keyed (or String-keyed, from a JSON body).
        def field(hash, name)
          hash.is_a?(Hash) ? hash.fetch(name) { hash[name.to_s] } : nil
        end
        private_class_method :field
      end
    end
  end
end
