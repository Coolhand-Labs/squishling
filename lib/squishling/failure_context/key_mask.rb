# frozen_string_literal: true

module Squishling
  module FailureContext
    # Replaces every Hash key of a result that its output schema doesn't declare (see FailureContext,
    # `mask_keys`). A sanitizer is offered a result's values and never its keys (keys are schema, not data), so a
    # hardened path that builds a key from its input would otherwise send that input to the provider as it is.
    #
    # The schema is followed as far as it says what a value holds: `properties`, `items` and `prefixItems`, a map's
    # `additionalProperties`, `allOf`/`anyOf`/`oneOf` branches (a key any branch declares is kept), and `$ref`s within
    # the schema. Where it says nothing (a free-form object with no `properties`, a `$ref` that leads out of the
    # schema, a `patternProperties` map) every key is unknown, so the mask errs toward hiding. Values are never changed.
    #
    # An unknown key becomes MASK, and when a level holds several, `[key 2]`, `[key 3]`, ... in the order they come (a
    # name a declared property already has is skipped), so none collapses into another and none says anything of what it
    # replaced but how many there were.
    class KeyMask
      MASK = "[key]"
      # What a message says when it can't be rewritten to leave no key in it.
      UNREADABLE = "the result does not match the output schema"
      # Keywords whose schemas apply to the very value the schema is applied to.
      BRANCHES = %w[allOf anyOf oneOf].freeze

      # root is the output schema as a JSON Schema Hash. What it masked is remembered, so a message that quotes where
      # in the data something sits can say where in the masked data it sits (see #message).
      def initialize(root)
        @root = root
        @pointers = { "" => "" }
      end

      # data (plain JSON data, string keys) with its undeclared keys masked.
      def call(data) = mask(data, [@root], "", "")

      # A schema message `text` that quotes `pointer` (a JSON pointer into the data `call` was given, in backticks, as
      # json_schemer writes it), with the pointer of the masked data instead. UNREADABLE for one that doesn't quote a
      # pointer the mask knows, so no key can be left in it. The root has no pointer to quote.
      def message(text, pointer)
        masked = @pointers[pointer]
        return UNREADABLE unless masked
        return text if pointer.empty?

        quoted = "`#{pointer}`"
        text.include?(quoted) ? text.gsub(quoted) { "`#{masked}`" } : UNREADABLE
      end

      private

      # value with the keys its schemas (nodes) don't declare masked; from and to are its JSON pointers before and
      # after.
      def mask(value, nodes, from, to)
        case value
        when Hash then mask_hash(value, applying(nodes), from, to)
        when Array then mask_items(value, applying(nodes), from, to)
        else value
        end
      end

      def mask_items(items, nodes, from, to)
        items.each_with_index.map { |item, index| mask_item(item, nodes, index, from, to) }
      end

      def mask_item(item, nodes, index, from, to)
        mask(item, item_schemas(nodes, index), *enter(from, to, index.to_s, index.to_s))
      end

      def mask_hash(hash, nodes, from, to)
        declared = nodes.flat_map { |node| properties(node).keys }
        names = unused_names(declared, hash.size)
        hash.each_with_object({}) do |(key, value), masked|
          kept = declared.include?(key)
          name = kept ? key : names.shift
          masked[name] = mask(value, member_schemas(nodes, key, kept), *enter(from, to, key, name))
        end
      end

      # The schemas of a member: the property's own, or what `additionalProperties` says of an undeclared one.
      def member_schemas(nodes, key, declared)
        declared ? nodes.filter_map { |node| properties(node)[key] } : schemas(nodes, "additionalProperties")
      end

      # The pointers of a member, remembered.
      def enter(from, to, key, name)
        source = "#{from}/#{escape(key)}"
        @pointers[source] = "#{to}/#{escape(name)}"
        [source, @pointers[source]]
      end

      def escape(token) = token.gsub("~", "~0").gsub("/", "~1")

      # MASK, `[key 2]`, `[key 3]`, ..., enough for every key of a Hash, without the names declared.
      def unused_names(declared, count)
        (1..).lazy.map { |number| number == 1 ? MASK : "[key #{number}]" }.reject { |name| declared.include?(name) }
          .first(count)
      end

      # The schemas of one item: what `items` says of every one, or of this position in a tuple (`prefixItems`, or a
      # list under `items` as draft 7 wrote it, with what follows it under `items` or `additionalItems`).
      def item_schemas(nodes, index) = nodes.filter_map { |node| item_schema(node, index) }.grep(Hash)

      def item_schema(node, index)
        prefixed = node["prefixItems"].is_a?(Array)
        tuple = prefixed ? node["prefixItems"] : node["items"]
        return tuple unless tuple.is_a?(Array)

        rest = node[prefixed ? "items" : "additionalItems"]
        index < tuple.size ? tuple[index] : rest
      end

      # The schemas under a keyword that holds one (a Hash; `true` and `false` say nothing).
      def schemas(nodes, keyword) = nodes.filter_map { |node| node[keyword] }.grep(Hash)

      def properties(node) = node["properties"].is_a?(Hash) ? node["properties"] : {}

      # The schema objects that apply to a value: the nodes, and what their references and branches lead to. seen stops
      # a schema that refers back to itself.
      def applying(nodes, seen = {}.compare_by_identity)
        nodes.flat_map do |node|
          next [] if !node.is_a?(Hash) || seen.key?(node)

          seen[node] = true
          [node, *applying(leading_from(node), seen)]
        end
      end

      def leading_from(node) = [referenced(node["$ref"]), *BRANCHES.flat_map { |keyword| Array(node[keyword]) }]

      # The schema a reference within this one leads to, or nil.
      def referenced(ref)
        return @root if ref == "#"

        tokens = Schema::Pointer.tokens(ref)
        tokens && Schema::Pointer.dig(@root, tokens)
      end
    end
  end
end
