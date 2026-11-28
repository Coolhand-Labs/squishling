# frozen_string_literal: true

module Squishling
  module Adapter
    # SQUISHLING_ADAPTER: the name of a registered adapter, or of one in config.adapters, that Squishling uses for every
    # request whose step doesn't pick an adapter itself, ahead of config.adapter. Read each time the adapter is
    # resolved, never at load, so a process (or a test) can set it late. Unset or blank changes nothing.
    module Override
      ENV_VAR = "SQUISHLING_ADAPTER"
      SAFE_NAME = /\A[a-z][a-z0-9_]{0,63}\z/i
      private_constant :SAFE_NAME

      module_function

      # The name asked for as a Symbol, nil when the variable is unset or blank.
      def name
        value = ENV.fetch(ENV_VAR, nil).to_s.strip
        value.to_sym unless value.empty?
      end

      # The ConfigurationError for a name that is neither configured nor registered. The name is repeated only when
      # it is a plain identifier, so a variable set to something else (a secret pasted in the wrong place) never
      # reaches an error message or a log.
      def unknown(name, configured)
        shown = SAFE_NAME.match?(name) ? " #{name.inspect}" : ""
        named = configured.empty? ? "" : "; config.adapters: #{configured.map(&:inspect).join(', ')}"
        ConfigurationError.new("#{ENV_VAR} names an adapter that isn't registered or configured#{shown} " \
                               "(registered: #{Adapter.type_list}#{named})")
      end
    end
  end
end
