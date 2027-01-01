# frozen_string_literal: true

module Squishling
  class Schema
    # A local `$ref` ("#/$defs/name") read as the JSON pointer it is, the way json_schemer reads it, so what checks a
    # schema (SchemaStrictness) and what walks it (FailureContext::KeyMask) find the same target the validator does.
    module Pointer
      module_function

      # The unescaped tokens of a local reference, or nil for any other reference. Decoded as json_schemer does, form
      # decoding included (a "+" is a space). A malformed escape is the validator's to refuse when the schema is built.
      def tokens(ref)
        return unless ref.is_a?(String) && ref.start_with?("#/")

        URI.decode_www_form_component(ref.delete_prefix("#/")).split("/", -1).map { |token| unescape(token) }
      rescue ArgumentError
        nil
      end

      # The node of root the tokens lead to, or nil.
      def dig(root, tokens) = tokens.reduce(root) { |node, token| node && step(node, token) }

      def step(node, token)
        case node
        when Hash then node[token]
        when Array then token.match?(/\A\d+\z/) ? node[token.to_i] : nil
        end
      end

      def unescape(token) = token.gsub("~1", "/").gsub("~0", "~")
    end
  end
end
