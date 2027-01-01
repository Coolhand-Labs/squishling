# frozen_string_literal: true

module Squishling
  # A keyword sent under the name of an input already bound from a positional (`call(1, x: 2)` for
  # `def call(x, **opts)`): the inputs are keyed by name, so one would silently replace the other.
  module ArgumentClash
    MESSAGE = "a keyword has the same name as this positional input"

    module_function

    # Raises one InputRejectedError listing every clash. The path is the input's own name (a parameter the developer
    # declared, or argN), never the caller's key (a String key is data) or either value.
    def check!(label, bound, kwargs)
      return if kwargs.empty?

      sent = kwargs.keys.to_set(&:to_s)
      clashes = bound.keys.select { |name| sent.include?(name.to_s) }
      return if clashes.empty?

      rejections = clashes.map { |name| InputRejectedError::Rejection.new(Payload.join("arguments", name), MESSAGE) }
      raise InputRejectedError.new(rejections, label:)
    end
  end
end
