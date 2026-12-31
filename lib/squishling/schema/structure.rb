# frozen_string_literal: true

module Squishling
  class Schema
    # Checks that the keywords of a raw JSON Schema hold the kind of value JSON Schema gives them: a subschema where one
    # is expected, a list of them under `anyOf`, a map of names to schemas under `properties`, and so on. json_schemer
    # either raises a bare NoMethodError for one that doesn't (`properties: "x"`, `prefixItems: "x"`) or builds it and
    # fails on the first reply (`items: 5`), so it is refused here, when the schema is built and in Squishling.verify,
    # as a ConfigurationError naming the JSON path, never the value.
    #
    # Only a keyword's own shape is checked, not its meaning: a boolean schema (`true`/`false`) is a schema, and
    # `items` may still be a list, as in the older drafts. Only keywords that hold schemas are walked: `enum`, `const`,
    # `default`, `examples`, `$comment`, and an extension keyword (`x-ui`) are data, and a name in a map of schemas
    # (a property called `items`) is no keyword.
    module Structure
      # Keywords whose value is a map of names to schemas.
      SCHEMA_MAPS = (Schema::SCHEMA_MAPS + %w[dependentSchemas]).freeze
      # Keywords whose value is one schema.
      SCHEMAS = %w[additionalProperties additionalItems unevaluatedItems unevaluatedProperties contains propertyNames
                   contentSchema not if then else].freeze
      # Keywords whose value is a list of schemas.
      SCHEMA_LISTS = %w[allOf anyOf oneOf prefixItems].freeze
      # The remaining keywords, by what their value must be (and how to say so): a number (the limits), a String
      # (references, identifiers, and content encodings), or one of the rest. An exclusive bound is a number, or in
      # draft 4 a boolean that makes `minimum`/`maximum` exclusive.
      NUMBER = ["a number", ->(value) { value.is_a?(Numeric) }].freeze
      STRING = ["a String", ->(value) { value.is_a?(String) }].freeze
      NUMBERS = %w[minimum maximum multipleOf minLength maxLength minItems maxItems minProperties maxProperties
                   minContains maxContains].freeze
      STRINGS = %w[$ref $id $schema $anchor $dynamicRef $dynamicAnchor $recursiveRef contentEncoding
                   contentMediaType].freeze
      LEAVES = {
        "exclusiveMinimum" => ["a number or a boolean", ->(value) { bound?(value) }],
        "exclusiveMaximum" => ["a number or a boolean", ->(value) { bound?(value) }],
        "required" => ["a list of Strings", ->(value) { strings?(value) }],
        "enum" => ["a list", ->(value) { value.is_a?(Array) }],
        "type" => ["a String or a list of Strings", ->(value) { value.is_a?(String) || strings?(value) }]
      }.merge(NUMBERS.to_h { |name| [name, NUMBER] }, STRINGS.to_h { |name| [name, STRING] }).freeze

      # What json_schemer raises, while parsing a schema, for a keyword whose value is the wrong kind.
      ERRORS = [NoMethodError, TypeError, ArgumentError].freeze

      # What json_schemer raises for a content keyword it has no decoder for.
      CONTENT_ERRORS = [JSONSchemer::UnknownContentEncoding, JSONSchemer::UnknownContentMediaType].freeze

      module_function

      # The raw Hash as plain JSON data (see Schema.jsonify). One that contains itself, or is nested deeper than JSON
      # allows, has no JSON form, so it is refused as a ConfigurationError.
      def jsonify(raw)
        refuse_cycles!(raw, "#", {}.compare_by_identity)
        Schema.jsonify(raw)
      rescue JSON::NestingError, SystemStackError => e
        raise ConfigurationError, "output_schema is nested too deeply to be a JSON Schema (#{e.class})"
      end

      # around holds the Hashes and Arrays that contain node, so one used in two places is not a cycle.
      def refuse_cycles!(node, path, around)
        return unless node.is_a?(Hash) || node.is_a?(Array)
        raise ConfigurationError, "output_schema contains itself at #{path}" if around.key?(node)

        around[node] = true
        children = node.is_a?(Hash) ? node : node.each_index.zip(node)
        children.each { |name, value| refuse_cycles!(value, "#{path}/#{name}", around) }
        around.delete(node)
      end

      # The ConfigurationError for one of ERRORS, which carries the error's class and no message (it can hold a value).
      def refuse!(error)
        raise ConfigurationError,
          "output_schema has a keyword whose value is the wrong kind for JSON Schema (#{error.class}), in a " \
          "keyword Squishling doesn't check, or one it can't name a path for (such as under a $ref's target)"
      end

      # Runs the block (json_schemer building a schema), where one of ERRORS is a keyword that Structure.check! doesn't
      # walk to or doesn't know. Only the build and the ref resolution are guarded, so no error of Squishling's own
      # is reworded. A content keyword's value is refused the same way when json_schemer doesn't know it.
      def guarding
        yield
      rescue *CONTENT_ERRORS => e
        raise ConfigurationError, "output_schema has a contentEncoding or contentMediaType that isn't supported " \
                                  "(#{e.class})"
      rescue *ERRORS => e
        refuse!(e)
      end

      # Raises ConfigurationError naming each place whose value is the wrong kind, by JSON path and never the value.
      def check!(schema, path = "#")
        problems = []
        subschema(schema, path, problems)
        return if problems.empty?

        raise ConfigurationError, "output_schema isn't a well-formed JSON Schema: #{problems.join('; ')}"
      end

      def subschema(node, path, problems)
        case node
        when true, false then nil
        when Hash then node.each { |name, value| keyword(name, value, "#{path}/#{name}", problems) }
        else problems << "#{path} must be an object or a boolean (a schema)"
        end
      end

      def keyword(keyword, value, path, problems)
        if SCHEMA_MAPS.include?(keyword) then map(value, path, problems)
        elsif SCHEMAS.include?(keyword) then subschema(value, path, problems)
        elsif SCHEMA_LISTS.include?(keyword) then list(value, path, problems)
        elsif keyword == "items" then items(value, path, problems)
        elsif keyword == "dependentRequired" then dependent_required(value, path, problems)
        elsif keyword == "dependencies" then dependencies(value, path, problems)
        else leaf(keyword, value, path, problems)
        end
      end

      # One schema, or a list of them in the older drafts' tuple form.
      def items(value, path, problems)
        value.is_a?(Array) ? list(value, path, problems) : subschema(value, path, problems)
      end

      def map(value, path, problems)
        return problems << "#{path} must be an object (a map of names to schemas)" unless value.is_a?(Hash)

        value.each { |name, schema| subschema(schema, "#{path}/#{name}", problems) }
      end

      def list(value, path, problems)
        return problems << "#{path} must be a list of schemas" unless value.is_a?(Array)

        value.each_with_index { |schema, index| subschema(schema, "#{path}/#{index}", problems) }
      end

      def dependent_required(value, path, problems)
        unless value.is_a?(Hash) && value.values.all? { |names| strings?(names) }
          problems << "#{path} must be an object (a map of names to lists of Strings)"
        end
      end

      # The draft 7 form: a map of names to a schema or, as in dependentRequired, to a list of names.
      def dependencies(value, path, problems)
        return problems << "#{path} must be an object (a map of names to schemas or lists)" unless value.is_a?(Hash)

        value.each { |name, item| subschema(item, "#{path}/#{name}", problems) unless strings?(item) }
      end

      def bound?(value)
        value.is_a?(Numeric) || [true, false].include?(value)
      end

      def leaf(keyword, value, path, problems)
        description, valid = LEAVES[keyword]
        problems << "#{path} must be #{description}" if valid && !valid.call(value)
      end

      # A $ref's target, checked for keywords of the wrong shape: #check! walks only where schemas are kept,
      # and a $ref can point anywhere (under an extension keyword, say). Returns the target.
      def target!(target)
        check!(target.value, "##{target.schema_pointer}")
        target
      end

      def strings?(value)
        value.is_a?(Array) && value.all?(String)
      end
    end
  end
end
