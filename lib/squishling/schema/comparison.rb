# frozen_string_literal: true

module Squishling
  class Schema
    # Whether nodes of two JSON Schemas say the same thing, with references to each side's own shared definitions
    # ($defs) followed: one name can hold a different definition on each side. Only `$defs` is followed, which is where
    # Schematist's `define` puts them; any other `$ref` (such as "#", the whole schema, or one into the draft-07
    # `definitions`) is compared as written. A block picks what counts in a node (see Schema.shape); without one, all of
    # it.
    class Comparison
      # The name of the shared definition a reference leads into, or nil for any other reference.
      def self.definition_name(reference)
        root, keyword, name = path(reference)
        name if root == "#" && keyword == "$defs"
      end

      # The parts of a reference's JSON pointer, unescaped as json_schemer does, form decoding and all (a "+" is a
      # space), so a reference leads here into the definition the validator finds. One it can't decode never gets here:
      # json_schemer refuses it when the schema is built.
      def self.path(reference)
        URI.decode_www_form_component(reference).split("/").map { |part| part.gsub("~1", "/").gsub("~0", "~") }
      end

      def initialize(own, other, &view)
        @view = view || :itself.to_proc
        @own, @other = [own, other].map { |schema| Hash.new { |known, ref| known[ref] = resolve(ref, schema) } }
      end

      def same?(own, other) = alike?(@view.call(own), @view.call(other), Set.new)

      private

      # seen holds the pairs already being compared. A recursive definition leads back to one, which adds nothing new.
      def alike?(own, other, seen)
        return true unless seen.add?([own.object_id, other.object_id])

        followed = [follow(own, @own), follow(other, @other)]
        return alike?(*followed, seen) unless followed.first.equal?(own) && followed.last.equal?(other)

        alike_content?(own, other, seen)
      end

      def alike_content?(own, other, seen)
        case [own, other]
        in [Hash, Hash] then alike_hashes?(own, other, seen)
        in [Array, Array] then own.size == other.size && own.zip(other).all? { |items| alike?(*items, seen) }
        else own == other
        end
      end

      # A `$ref` can have other keywords beside it, such as a description, so it is followed here too.
      def alike_hashes?(own, other, seen)
        return false unless own.keys.sort == other.keys.sort

        own.all? do |key, value|
          pair = [value, other[key]]
          pair = [@own[value] || value, @other[other[key]] || other[key]] if key == "$ref" && pair.all?(String)
          alike?(*pair, seen)
        end
      end

      # What a node stands for: the definition, when a reference to one is all it holds.
      def follow(node, definitions)
        return node unless node.is_a?(Hash) && node.size == 1 && node["$ref"].is_a?(String)

        definitions[node["$ref"]] || node
      end

      def resolve(reference, schema)
        return unless self.class.definition_name(reference)

        parts = self.class.path(reference).drop(1)
        @view.call(parts.inject(schema) { |node, part| node.is_a?(Array) ? node.at(part.to_i) : node.fetch(part) })
      end
    end
  end
end
