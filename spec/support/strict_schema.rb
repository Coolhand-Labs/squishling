# frozen_string_literal: true

# For a spec about something other than strictness (typing, $ref resolution) that writes its raw schemas compactly:
# fills in what a strict schema says. Every object with `properties` that doesn't already say so gets all its
# properties in `required` and `additionalProperties: false`; what a schema does say is kept. Specs about strictness
# itself never use it.
module StrictSchema
  DATA = %w[enum const default examples].freeze

  def strict(node)
    case node
    when Array then node.map { |item| strict(item) }
    when Hash then filled(node.to_h { |key, value| [key, DATA.include?(key) ? value : strict(value)] })
    else node
    end
  end

  private

  def filled(node)
    return node unless node["properties"].is_a?(Hash)

    { "required" => node["properties"].keys, "additionalProperties" => false }.merge(node)
  end
end
