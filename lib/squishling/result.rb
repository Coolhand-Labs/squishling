# frozen_string_literal: true

module Squishling
  # Builds Data classes from a JSON Schema so both the LLM and hardened paths return
  # the same typed object.
  module Result
    # Property names a generated class can't take: a Data member of the same name replaces the method, which the
    # result (or Squishling) needs. result_spec.rb probes every Object, Kernel, and Data method, so a method a newer
    # Ruby adds can't slip through unreserved. The serialization hooks (JSON, YAML, Marshal) and Squishling's own
    # `to_squishling` are listed by hand: a member of that name would be called in place of the hook, so the result
    # would serialize as that field's value, or raise.
    RESERVED_NAMES = %i[
      squished? squishling_squished []
      class is_a? kind_of? instance_of? inspect to_s to_h hash == != ! eql? equal? members deconstruct_keys with dup
      to_ary to_str to_hash to_proc
      respond_to? to_squishling to_json as_json to_yaml encode_with init_with marshal_dump marshal_load _dump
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

      # True when this result came from the LLM rather than from the hardened path or a squish_fallback.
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

    # Builds (memoized, so recursive schemas work) one Data class per object schema and one converter per array schema,
    # from the validator's parsed schema, where every $ref is already resolved and none only leads back to itself (see
    # Schema#refuse_endless!).
    class Builder
      IDENTITY = ->(value, _squished) { value.is_a?(Hash) ? value.transform_keys(&:to_sym) : value }

      def initialize
        @classes = {}.compare_by_identity
        @array_converters = {}.compare_by_identity
        @canonical = {}.compare_by_identity
        @by_place = {}
      end

      # Returns a Data class, or nil when the schema isn't an object with properties: that of the first object a chain
      # of $refs leads to.
      def class_for(schema)
        target = resolve(schema)
        object_class(target) || (class_for(target) unless target.equal?(schema))
      end

      private

      def object_class(schema)
        properties = schema.parsed["properties"]
        return nil unless properties&.value.is_a?(Hash)

        schema = canonical(schema)
        return @classes[schema] if @classes.key?(schema)

        require_object_type!(schema.value)
        klass = @classes[schema] = define_class(schema.value)
        # Memoized first so recursive schemas stop; typing the fields builds nested classes now, so a bad
        # property name in any object the result types (nested, array items, resolved $refs) raises at schema build.
        klass.instance_variable_set(:@squishling_fields, fields_for(properties.parsed))
        klass
      end

      # json_schemer parses a schema again for each way a pointer reaches it through a keyword it doesn't know (such as
      # `components`). Those copies are told by where they are, and by value in case two resources declare the same $id.
      def canonical(schema)
        @canonical[schema] ||= (@by_place[[schema.absolute_keyword_location, schema.value]] ||= schema)
      end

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
      rescue ArgumentError => e
        # Data.define refuses a name that can't be a member ("a="), with its own message and no hint at the cause.
        raise ConfigurationError,
          "output_schema has a property name that can't be a result member (#{e.message}). Rename the field", cause: nil
      end

      def property_names(schema)
        names = schema["properties"].keys.map(&:to_sym)
        clashes = names & RESERVED_NAMES
        return names if clashes.empty?

        raise ConfigurationError,
          "output_schema property names clash with methods the result needs: #{clashes.join(', ')}. " \
          "Rename the field(s) (e.g. `class` to `ticket_class`)"
      end

      def converter_for(property) = typed_converter(property, {}.compare_by_identity) || IDENTITY

      # The converter of the first schema along a property's chain of $refs that types anything, or nil. `properties`
      # next to a $ref count only when a longer chain leads to them: where the property has, or directly references,
      # such a schema, what that $ref leads to is tried instead.
      #
      # chain holds the ones visited, none of which types anything if the walk gets back to it: two unions can share a
      # branch, and one can lead back to itself when a discriminator picks its branch.
      def typed_converter(property, chain)
        return if chain.key?(property)

        chain[property] = true
        schema = resolve(property)
        own = own_converter(schema, chain)
        own || schema.equal?(property) ? own : typed_converter(schema, chain)
      end

      def own_converter(schema, chain)
        # `optional` (anyOf [schema, null]) is typed as its schema; nil passes through every converter.
        if (branch = nullable_branch(schema))
          typed_converter(branch, chain)
        elsif (klass = object_class(resolve(schema)))
          ->(value, squished) { value.is_a?(Hash) ? klass.from_h(value, squished:) : value }
        elsif typed_array?(schema)
          array_converter(schema)
        end
      end

      # An array is typed through its `items` or its `prefixItems` positions. A tuple without `of:` has no `items` (or
      # `items: false`), and its first positions are typed all the same.
      def typed_array?(schema) = [schema.parsed["items"]&.value, prefix_keyword(schema)].any?

      # Memoized before its items are typed, so an array whose items lead back to it stops too.
      def array_converter(schema)
        schema = canonical(schema)
        return @array_converters[schema] if @array_converters.key?(schema)

        prefix = []
        item = IDENTITY
        converter = lambda do |value, squished|
          next IDENTITY.call(value, squished) unless value.is_a?(Array)

          value.map.with_index { |v, index| prefix.fetch(index, item).call(v, squished) }
        end
        @array_converters[schema] = converter
        prefix = prefix_converters(schema)
        items = schema.parsed["items"]&.parsed
        # An older draft's tuple is an Array of schemas, left untyped.
        item = converter_for(items) if items.is_a?(JSONSchemer::Schema)
        converter
      end

      # One converter per prefixItems position.
      def prefix_converters(schema) = prefix_keyword(schema)&.parsed&.map { |position| converter_for(position) } || []

      # The prefixItems keyword, nil where there is none or an older draft doesn't know it (its positions don't apply).
      def prefix_keyword(schema)
        prefix = schema.parsed["prefixItems"]
        prefix unless prefix.nil? || prefix.is_a?(JSONSchemer::Schema::UNKNOWN_KEYWORD_CLASS)
      end

      # The single non-null branch of an anyOf/oneOf. Unions with several non-null branches are
      # ambiguous, so their values are left untyped.
      def nullable_branch(schema)
        union = schema.parsed["anyOf"] || schema.parsed["oneOf"]
        return unless union

        branches = union.parsed.reject { |branch| null?(branch) }
        branches.first if branches.size == 1
      end

      # Whether a schema, or the one its $refs lead to when it has no type of its own, is `type: "null"`.
      def null?(schema)
        target = resolve(schema)
        type = target.parsed["type"]
        return type.value == "null" if type

        !target.equal?(schema) && null?(target)
      end

      # The schema a local $ref points at (one hop), or the schema itself.
      def resolve(schema)
        ref = schema.parsed["$ref"]
        ref&.value&.start_with?("#/") ? ref.ref_schema : schema
      end
    end
  end
end
