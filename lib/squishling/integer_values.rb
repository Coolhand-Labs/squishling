# frozen_string_literal: true

module Squishling
  # JSON Schema counts an integral number written as a float (`3.0`, `1e3`) as an `integer`, so such a value passes
  # validation, and both paths (JSON.parse of a reply, Schema.jsonify of a hardened return) hand it over as a Ruby
  # Float. Schema#build runs every validated value through here first, so a field typed `integer` always holds an
  # Integer in the result, whichever path built it.
  #
  # The value is walked with the schema (properties, items, $refs, and the branch of a union that accepts it), so
  # only a value some schema node types as an integer changes. A `number` field keeps its Float, and so does a value
  # that a node typed `number` also accepts.
  module IntegerValues
    class << self
      # The data with each integral Float that a schema node of type `integer` accepts replaced by the Integer.
      def call(schema, value)
        case value
        when Float then integer?(applicable(schema, value, []), value) ? value.to_i : value
        when Hash then applicable(schema, value, []).reduce(value) { |memo, node| members(node, memo) }
        when Array then applicable(schema, value, []).reduce(value) { |memo, node| items(node, memo) }
        else value
        end
      end

      private

      # The schema and every schema that applies to the same value through it: its $ref's target, the first branch
      # of an anyOf/oneOf that accepts the value, and each allOf branch.
      def applicable(schema, value, found)
        found << schema
        keywords = schema.parsed
        followed(keywords, value).each { |target| applicable(target, value, found) }
        found
      end

      def followed(keywords, value)
        unions = Schema::UNION_KEYWORDS.filter_map { |keyword| keywords[keyword]&.parsed&.find { |b| b.valid?(value) } }
        [local_ref(keywords["$ref"]), *unions, *keywords["allOf"]&.parsed].compact
      end

      def local_ref(ref)
        ref.ref_schema if ref&.value.is_a?(String) && ref.value.start_with?("#")
      end

      def integer?(nodes, value)
        return false unless value.finite? && value == value.floor

        types = nodes.flat_map { |node| Array(node.parsed["type"]&.value) }
        types.include?("integer") && !types.include?("number")
      end

      def members(node, hash)
        properties = node.parsed["properties"]&.parsed
        return hash unless properties.is_a?(Hash)

        hash.to_h do |key, value|
          property = properties[key.to_s]
          [key, property ? call(property, value) : value]
        end
      end

      def items(node, list)
        prefix = node.parsed["prefixItems"]&.parsed
        rest = node.parsed["items"]&.parsed
        list.each_with_index.map do |value, index|
          schema = (prefix[index] if prefix.is_a?(Array)) || (rest if rest.is_a?(JSONSchemer::Schema))
          schema ? call(schema, value) : value
        end
      end
    end
  end
end
