# frozen_string_literal: true

module Squishling
  # Builds Data classes from a JSON Schema so both the LLM and deterministic paths return
  # the same typed object.
  module Result
    # Property names a generated class can't take: a Data member of the same name replaces the method, which the
    # result (or Squishling) needs. result_spec.rb probes every Object, Kernel, and Data method, so a method a newer
    # Ruby adds can't slip through unreserved.
    RESERVED_NAMES = %i[
      squished? squishling_squished []
      class is_a? kind_of? inspect to_s to_h hash == eql? members deconstruct_keys with dup
      send public_send
      __send__ object_id __id__
      initialize initialize_copy initialize_dup initialize_clone respond_to_missing?
    ].freeze

    # Mixed into every generated result class.
    module Instance
      def initialize(squishling_squished: false, **attrs)
        @squished = squishling_squished
        super(**attrs)
      end

      # True when this result came from the LLM rather than Ruby code.
      def squished?
        @squished
      end

      def [](key)
        members.include?(key.to_sym) ? public_send(key.to_sym) : nil
      end

      def to_h
        super.transform_values { |value| Result.deep_to_h(value) }
      end
    end

    module ClassMethods
      def from_h(hash, squished: false)
        hash = hash.transform_keys(&:to_sym)
        attrs = members.to_h { |member| [member, @squishling_fields[member].call(hash[member], squished)] }
        new(squishling_squished: squished, **attrs)
      end
    end

    class << self
      def build(validator)
        Builder.new.class_for(validator)
      end

      def deep_to_h(value)
        case value
        when Instance then value.to_h
        when Array then value.map { |item| deep_to_h(item) }
        else value
        end
      end
    end

    # Builds one Data class per object schema, using the validator's resolved references and schema identities.
    class Builder
      IDENTITY = ->(value, _squished) { value.is_a?(Hash) ? value.transform_keys(&:to_sym) : value }
      TYPING_KEYWORDS = %w[properties items anyOf oneOf].freeze

      def initialize
        @classes = {}.compare_by_identity
        @array_converters = {}.compare_by_identity
      end

      # Returns a Data class, or nil when the schema isn't an object with properties.
      def class_for(schema)
        schema = resolve(schema)
        return unless schema

        properties = schema.parsed["properties"]&.parsed
        return nil unless properties.is_a?(Hash)

        return @classes[schema] if @classes.key?(schema)

        require_object_type!(schema.value)
        klass = @classes[schema] = define_class(schema.value)
        # Memoized first so recursive schemas stop; typing the fields builds nested classes now, so a bad
        # property name in any object the result types (nested, array items, resolved $refs) raises at schema build.
        klass.instance_variable_set(:@squishling_fields, fields_for(properties))
        klass
      end

      private

      # `properties` alone constrains objects only, so a schema without `type: "object"` accepts a String or Array
      # that would then sit in the typed result where a nested result is expected. A raw Hash schema must say so.
      def require_object_type!(schema)
        type = schema["type"]
        return if type == "object" || (type.is_a?(Array) && type.include?("object"))

        raise ConfigurationError,
          "output_schema has a schema with `properties` whose `type` isn't \"object\" (or missing), so a non-object " \
          "value would pass validation and end up in the typed result. Set `type: \"object\"` on it " \
          "(a union such as [\"object\", \"null\"] is also fine)"
      end

      def fields_for(properties)
        properties.to_h { |key, property| [key.to_sym, converter_for(property)] }
      end

      def define_class(schema)
        klass = Data.define(*property_names(schema))
        klass.include(Instance)
        klass.extend(ClassMethods)
        klass
      end

      def property_names(schema)
        names = schema["properties"].keys.map(&:to_sym)
        clashes = names & RESERVED_NAMES
        return names if clashes.empty?

        raise ConfigurationError,
          "output_schema property names clash with methods the result needs: #{clashes.join(', ')}. " \
          "Rename the field(s) (e.g. `class` to `ticket_class`)"
      end

      def converter_for(property)
        property = non_null_schema(property)
        return IDENTITY unless property

        if (klass = class_for(property))
          ->(value, squished) { value.is_a?(Hash) ? klass.from_h(value, squished:) : value }
        elsif property.value["items"]
          array_converter(property)
        else
          IDENTITY
        end
      end

      # Register the converter before building its item converter so a recursive array can refer back to it.
      # Only the items recurse at runtime, after the schema and all of its converters have been built.
      def array_converter(schema)
        return @array_converters[schema] if @array_converters.key?(schema)

        item = nil
        @array_converters[schema] = lambda do |value, squished|
          value.is_a?(Array) ? value.map { |v| item.call(v, squished) } : value
        end
        item = converter_for(schema.parsed["items"]&.parsed_schema)
        @array_converters.fetch(schema)
      end

      # `optional` (anyOf [schema, null]) is typed as its schema. A cycle of wrappers has no concrete type.
      def non_null_schema(schema)
        seen = {}.compare_by_identity
        while (schema = resolve(schema))&.value.is_a?(Hash)
          return if seen.key?(schema)

          branch = nullable_branch(schema)
          return schema unless branch

          seen[schema] = true
          schema = branch
        end
        nil
      end

      # The single non-null branch of an anyOf/oneOf. Unions with several non-null branches are
      # ambiguous, so their values are left untyped.
      def nullable_branch(property)
        union = property.parsed["anyOf"] || property.parsed["oneOf"]
        return unless union

        branches = union.parsed.reject do |branch|
          target = resolve(branch)&.value
          target.is_a?(Hash) && target["type"] == "null"
        end
        branches.first if branches.size == 1
      end

      def resolve(schema)
        seen = {}.compare_by_identity
        while (ref = schema&.parsed&.[]("$ref")) && ref.value.start_with?("#/")
          return if seen.key?(schema)

          seen[schema] = true
          schema = ref.ref_schema
          # Keep a referenced schema's own typing rules. Walk on when it is only an alias.
          break if TYPING_KEYWORDS.any? { |keyword| schema.parsed.key?(keyword) }
        end
        schema
      end
    end
  end
end
