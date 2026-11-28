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

      # The adapter the name asks for, given config.adapters (a Hash) and config.adapter as set (current): one from
      # adapters, else a candidate of current's list of that name (with the options it was given, and whether or not
      # it is #available?: asking for it is the point), else current itself when it is of that registered class, else
      # the registered adapter built with no options. Built outside the lock (a constructor may load a gem), once for
      # each registered class. Raises ConfigurationError for a name that is none of these.
      def adapter(name, adapters:, current:)
        adapters[name] || (current.is_a?(Candidates) && current.named(name)) || registered(name, adapters, current)
      end

      private

      def registered(name, adapters, current)
        klass = Registry.fetch(name)
        raise unknown(adapters, current) unless klass
        return current if current.instance_of?(klass)

        cached = @lock.synchronize { @built[name] }
        return cached if cached.instance_of?(klass)

        built = Adapter.build(name, ENV_VAR)
        @lock.synchronize { @built[name] = @built[name].instance_of?(klass) ? @built[name] : built }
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
