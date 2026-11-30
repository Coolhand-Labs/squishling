# frozen_string_literal: true

module Squishling
  module Adapter
    # SQUISHLING_ADAPTER: the name of a registered adapter, or of one in config.adapters or in config.adapter's list,
    # that Squishling uses for every request whose step doesn't pick an adapter itself, ahead of config.adapter. Read
    # each time the adapter is resolved, never at load, so a process (or a test) can set it late. Unset or blank
    # changes nothing. An instance holds the adapters it built from a bare registered name, so each is built once.
    class Override
      ENV_VAR = "SQUISHLING_ADAPTER"

      # The name asked for as a Symbol, nil when the variable is unset or blank.
      def self.requested
        value = ENV.fetch(ENV_VAR, nil).to_s.strip
        value.to_sym unless value.empty?
      end

      def initialize
        @built = {}
        @lock = Mutex.new
      end

      # The adapter the name asks for, given config.adapters (a Hash), config.adapter as set (current) and the
      # adapter auto-detected so far (detected), in order:
      # 1. one from adapters;
      # 2. a candidate of current's list of that name (with the options it was given, and whether or not it is
      #    #available?: asking for it is the point);
      # 3. the adapter the developer configured that is of that registered class (see #configured);
      # 4. detected, when it is of that class: it was never configured, so it is only a bare build already made, and
      #    can't make a name ambiguous;
      # 5. the registered adapter built with no options, outside the lock (a constructor may load a gem), once for each
      #    registered class.
      # Raises ConfigurationError for a name that is none of these, and for a class more than one adapter is of.
      def adapter(name, adapters:, current:, detected:)
        adapters[name] || (current.is_a?(Candidates) && current.named(name)) ||
          registered(name, adapters, current, detected)
      end

      private

      def registered(name, adapters, current, detected)
        klass = Registry.fetch(name)
        raise unknown(adapters, current) unless klass

        configured(name, klass, adapters, current) || (detected if detected.instance_of?(klass)) || bare(name, klass)
      end

      # The one adapter the developer configured (in config.adapters, the candidate list, or config.adapter) that is of
      # klass, so naming a type picks the adapter they set up, options and all, not a bare one pointed at the provider's
      # default host. A single config.adapter of exactly klass wins, as the default adapter the name is about (it has no
      # name of its own for an error to ask the operator to use). Otherwise an adapter of exactly klass is preferred; an
      # instance of a subclass (a customised adapter) counts only when there is none. One instance configured in two
      # places is one adapter. More than one is a ConfigurationError (see #ambiguous); none is nil.
      def configured(name, klass, adapters, current)
        return current if current.instance_of?(klass)

        pool = configured_adapters(adapters, current, klass)
        found = pool.select { |_, adapter| adapter.instance_of?(klass) }
        found = pool if found.empty?
        raise ambiguous(name, found.map(&:first)) if found.size > 1

        found.dig(0, 1)
      end

      # [where it is configured, adapter] for each adapter set up that is a klass (or a subclass of it). The places are
      # names, never an adapter's options.
      def configured_adapters(adapters, current, klass)
        found = adapters.map { |key, adapter| ["config.adapters[#{key.inspect}]", adapter] }
        found << ["config.adapter", current] if current && !current.is_a?(Candidates)
        found = found.select { |_, adapter| adapter.is_a?(klass) }
        found += candidate_adapters(current, klass)
        found.uniq { |_, adapter| adapter.__id__ }
      end

      def candidate_adapters(current, klass)
        return [] unless current.is_a?(Candidates)

        current.built(klass).map { |place, adapter| ["config.adapter's #{place}", adapter] }
      end

      def bare(name, klass)
        cached = @lock.synchronize { @built[name] }
        return cached if cached.instance_of?(klass)

        built = Adapter.build(name, ENV_VAR)
        @lock.synchronize { @built[name] = @built[name].instance_of?(klass) ? @built[name] : built }
      end

      # The ConfigurationError for a registered name that more than one configured adapter is of. It lists where they
      # are configured (names, never options or credentials) so the variable can name one of them.
      def ambiguous(name, places)
        ConfigurationError.new("#{ENV_VAR} names #{name.inspect}, which #{places.size} configured adapters are of " \
                               "(#{places.join(', ')}); set #{ENV_VAR} to the config.adapters name (or the " \
                               "candidate's registered name) of the one to use; one with no name must first be given " \
                               "one in config.adapters")
      end

      # The ConfigurationError for a name that is neither configured nor registered, listing the names that would
      # work. The value is never repeated: a variable set to something else (a key pasted into the wrong place) never
      # reaches an error message or a log.
      def unknown(adapters, current)
        configured = adapters.keys + (current.is_a?(Candidates) ? current.types : [])
        named = configured.empty? ? "" : "; configured: #{configured.uniq.map(&:inspect).join(', ')}"
        ConfigurationError.new("#{ENV_VAR} names an adapter that isn't registered or configured " \
                               "(registered: #{Adapter.type_list}#{named})")
      end
    end
  end
end
