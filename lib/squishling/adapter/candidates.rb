# frozen_string_literal: true

module Squishling
  module Adapter
    # An ordered list of adapters for config.adapter, tried first to last (see Candidates.build): the first one that is
    # registered, whose gem is available, and that says it is #available? is the adapter requests go through. Immutable,
    # so it is shared across threads; which entry is usable is decided each time it is asked (#select), never cached.
    class Candidates
      # One entry of the list. type is its registered name (nil for an instance), label what messages call it, and
      # skipped why it was left out when the list was built (nil when there is an adapter).
      Entry = Data.define(:type, :label, :adapter, :skipped)

      UNREGISTERED = "not registered; is its gem in the bundle and loaded?"
      MISSING_GEM = "its gem isn't available"
      UNAVAILABLE = "it reports it can't run here (available? is false)"
      private_constant :UNREGISTERED, :MISSING_GEM, :UNAVAILABLE

      class << self
        # The list for an Array of config.adapter values (anything Adapter.build takes). A registered type is built now,
        # so a bad option fails at setup; one that isn't registered, or whose gem is missing, is skipped, not an error,
        # since a candidate is expected to be absent somewhere (a dev-only gem in production). An empty list, or an
        # entry that is none of the kinds, is a ConfigurationError.
        def build(list, where)
          raise ConfigurationError, "#{where} adapter: a list of adapters can't be empty" if list.empty?

          new(list.each_with_index.map { |value, index| entry(value, "#{where} adapter #{index}:") })
        end

        private

        def entry(value, where)
          type = type_of(value)
          return built(type, value, where) if type.nil? || Registry.fetch(type)

          Entry.new(type:, label: type.inspect, adapter: nil, skipped: UNREGISTERED)
        rescue Adapters::RubyLLM::MissingGemError
          Entry.new(type:, label: type.inspect, adapter: nil, skipped: MISSING_GEM)
        end

        def built(type, value, where)
          adapter = Adapter.build(value, where)
          Entry.new(type:, label: type ? type.inspect : "an instance of #{adapter.class}", adapter:, skipped: nil)
        end

        # The registered name a Symbol, String or Hash value names; nil for an instance (or anything Adapter.build
        # rejects, which then reports it).
        def type_of(value)
          name = value.is_a?(Hash) ? value.transform_keys(&:to_sym)[:type] : value
          name.to_s.to_sym if name.is_a?(Symbol) || name.is_a?(String)
        end
      end

      def initialize(entries)
        @entries = entries.freeze
        freeze
      end

      # The first usable adapter. Raises ConfigurationError, naming each candidate and why it was skipped, when none is.
      def select
        skipped = @entries.filter_map do |entry|
          reason = entry.skipped || (UNAVAILABLE unless available?(entry.adapter))
          return entry.adapter unless reason

          "#{entry.label} (#{reason})"
        end
        raise ConfigurationError, "config.adapter has no usable adapter; skipped #{skipped.join(', ')}. " \
                                  "End the list with an adapter that is always there, such as :ruby_llm with its gem"
      end

      # The built adapter of the entry of this registered name, whether or not it is #available?; nil if there is none.
      def named(name)
        @entries.find { |entry| entry.adapter && entry.type == name }&.adapter
      end

      def labels
        @entries.map(&:label)
      end

      # The entries' labels only: never an adapter's own state.
      def inspect
        "#<#{self.class.name} #{labels.join(', ')}>"
      end

      private

      def available?(adapter)
        !adapter.respond_to?(:available?) || adapter.available?
      end
    end
  end
end
