# frozen_string_literal: true

module Squishling
  module Adapter
    # An ordered list of adapters for config.adapter, tried first to last (see Candidates.build): the first one that is
    # registered, whose gem is available, and that says it is #available? is the adapter requests go through. Which
    # entry is usable is decided each time it is asked (#select), never cached, and the list is shared across threads.
    class Candidates
      # One entry of the list. type is its registered name (nil for an instance), label what messages call it, adapter
      # the adapter built when the list was assigned, and skipped why there is none. An entry that wasn't registered
      # then keeps its value (source, a Secret, since it may hold an API key) and where it came from, to be built once
      # it is registered. Its inspect is the label only.
      Entry = Data.define(:type, :label, :adapter, :skipped, :source, :where) do
        def inspect
          "#<entry #{label}>"
        end
        alias_method :to_s, :inspect
      end

      UNREGISTERED = "not registered; is its gem in the bundle and loaded?"
      MISSING_GEM = "its gem isn't available"
      UNAVAILABLE = "it reports it can't run here (available? is false)"
      private_constant :UNREGISTERED, :MISSING_GEM, :UNAVAILABLE

      class << self
        # The list for an Array of config.adapter values (anything Adapter.build takes). A registered type is built now,
        # so a bad option fails at setup. One that isn't registered, or whose gem is missing (an
        # Adapter::MissingGemError), is skipped, not an error, since a candidate is expected to be absent somewhere (a
        # dev-only gem in production); an unregistered one is built when it is registered later, whenever that happens.
        # An empty list, or an entry that is none of the kinds, is a ConfigurationError.
        def build(list, where)
          raise ConfigurationError, "#{where} adapter: a list of adapters can't be empty" if list.empty?

          new(list.each_with_index.map { |value, index| entry(value, "#{where} entry #{index}") })
        end

        private

        def entry(value, where)
          type = type_of(value)
          return built(type, value, where) if type.nil? || Registry.fetch(type)

          Entry.new(type:, label: type.inspect, adapter: nil, skipped: UNREGISTERED, source: Secret.new(value), where:)
        rescue MissingGemError
          Entry.new(type:, label: type.inspect, adapter: nil, skipped: MISSING_GEM, source: nil, where:)
        end

        def built(type, value, where)
          adapter = Adapter.build(value, where)
          label = type ? type.inspect : "an instance of #{adapter.class}"
          Entry.new(type:, label:, adapter:, skipped: nil, source: nil, where:)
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
        @late = {}.compare_by_identity
        @lock = Mutex.new
      end

      # The first usable adapter. Raises ConfigurationError, naming each candidate and why it was skipped, when none is.
      # An adapter's own #available? that raises propagates.
      def select
        skipped = @entries.filter_map do |entry|
          adapter, reason = resolve(entry)
          reason ||= (UNAVAILABLE unless available?(adapter))
          return adapter unless reason

          "#{entry.label} (#{reason})"
        end
        raise ConfigurationError, "config.adapter has no usable adapter; skipped #{skipped.join(', ')}. " \
                                  "End the list with an adapter that is always there, such as :ruby_llm with its gem"
      end

      # The built adapter of the entry of this registered name, whether or not it is #available?; nil if there is none.
      def named(name)
        @entries.filter_map { |entry| resolve(entry).first if entry.type == name }.first
      end

      # ["entry N (label)", adapter] for each entry of klass (or a subclass) that has an adapter now (built, or
      # registered since), usable or not. An entry that isn't of klass is never built here.
      def built(klass)
        @entries.each_with_index.filter_map do |entry, index|
          adapter = resolve(entry).first if of?(entry, klass)
          ["entry #{index} (#{entry.label})", adapter] if adapter
        end
      end

      # The registered names of the entries (not instances).
      def types
        @entries.filter_map(&:type)
      end

      def labels
        @entries.map(&:label)
      end

      # The entries' labels only: never an adapter's own state.
      def inspect
        "#<#{self.class.name} #{labels.join(', ')}>"
      end

      private

      # [the entry's adapter, why there is none]: the one built when the list was assigned, else (for an entry that
      # wasn't registered then) one built from its kept value as soon as its name is registered, once for each
      # registered class. Built outside the lock, since a constructor may load a gem.
      def resolve(entry)
        return [entry.adapter, nil] if entry.adapter
        return [nil, entry.skipped] unless entry.source && (klass = Registry.fetch(entry.type))

        cached = @lock.synchronize { @late[entry] }
        [cached.instance_of?(klass) ? cached : build_late(entry, klass), nil]
      rescue MissingGemError
        [nil, MISSING_GEM]
      end

      def build_late(entry, klass)
        built = Adapter.build(entry.source.reveal, entry.where)
        @lock.synchronize { @late[entry] = @late[entry].instance_of?(klass) ? @late[entry] : built }
      end

      # Whether the entry is, or will be once built, of klass: judged without building one that isn't built yet (a
      # registered name is always a Class: Registry.register checks).
      def of?(entry, klass)
        return entry.adapter.is_a?(klass) if entry.adapter

        registered = Registry.fetch(entry.type) if entry.type
        registered ? registered <= klass : false
      end

      def available?(adapter)
        !adapter.respond_to?(:available?) || adapter.available?
      end
    end
  end
end
