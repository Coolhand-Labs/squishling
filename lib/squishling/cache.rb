# frozen_string_literal: true

module Squishling
  # Prompt caching: whether a request asks the provider to cache the stable prompt (the purpose and the input note in
  # the system prompt), layered config -> class -> method -> squish! like generation params, and per escalation step.
  # A level declares true, false, :system, or a Hash of options (ttl: "1h"), and nil leaves it to the level above.
  # What a request carries is false (no cache controls) or a Hash of options ({} for the provider's default). Its
  # scope: key says where the cache point goes: :request (the default; the end of the whole request, per-call data
  # included) or :system (the end of the system prompt, so per-call data is never written). See
  # docs/configuration.md.
  module Cache
    SCOPES = %i[request system].freeze
    CACHE_CONTROL_KEYS = %i[cache_control].freeze

    module_function

    # One level's value, validated: nil (inherit), true, false, :system (shorthand for { scope: :system }), or a frozen
    # Hash with Symbol keys. Explicit provider caches (id:) are not supported: an adapter holds no state between
    # requests.
    def normalize(value, label)
      return value if value.nil? || [true, false].include?(value)
      return { scope: :system }.freeze if value == :system
      unless value.is_a?(Hash)
        raise ConfigurationError, "#{label} must be true, false, :system, or a Hash of options, got #{value.inspect}"
      end

      options = value.transform_keys(&:to_sym)
      raise ConfigurationError, "#{label}: id: (an explicit provider cache) isn't supported" if options.key?(:id)

      options[:scope] = options[:scope].to_sym if options[:scope].respond_to?(:to_sym)
      check_scope!(options, label)
      options.freeze
    end

    # What the request carries: the last level that declares a value wins (a Hash replaces, it doesn't merge), and no
    # level at all means off. true is the provider's default options.
    def resolve(*layers)
      value = layers.reverse.find { |layer| !layer.nil? }
      value == true ? {}.freeze : value || false
    end

    # Where a request's cache point goes: :request unless its options say :system. cache is the request's (false or a
    # Hash).
    def scope(cache)
      (cache && cache[:scope]) || :request
    end

    # The options for the provider: a request's cache without the scope: key, which is Squishling's own.
    def provider_options(cache)
      cache.except(:scope)
    end

    # Raises when a params Hash sets cache_control (in any ASCII letter case, like Params' reserved keys), a
    # request-wide cache point that would undo `cache:`'s (the system prompt by default). For an adapter that acts on
    # `cache:`; one that doesn't is free to pass the param on.
    def check_params!(params, label)
      return if Params.reserved_keys(params, CACHE_CONTROL_KEYS).empty?

      raise ConfigurationError, "#{label}: cache_control can't be set through params (it puts a cache point on the " \
                                "whole request); use cache: true, or cache: { scope: :request } with its options"
    end

    def check_scope!(options, label)
      return if !options.key?(:scope) || SCOPES.include?(options[:scope])

      raise ConfigurationError, "#{label}: scope: must be one of #{SCOPES.inspect}, got #{options[:scope].inspect}"
    end
  end
end
