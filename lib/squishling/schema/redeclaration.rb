# frozen_string_literal: true

module Squishling
  class Schema
    # The fields an experiment's challenger redeclares (output_schema_override), read against the method's own schema
    # (see Schema#with_overrides). Either side can hold shared definitions (Schematist's `define`, kept in $defs), and
    # one name can hold a different definition on each. So a field's type is compared through its references, and a
    # definition the challenger changes is added under a name of its own: the fields it leaves alone still point at the
    # method's.
    class Redeclaration
      # Keywords that name a place in the whole document, which a second copy of a definition would name twice.
      ANCHORS = %w[$anchor $dynamicAnchor $recursiveAnchor $id].freeze
      # References that find such a place by name, not by path: they count as using each definition that has one.
      DYNAMIC_REFERENCES = %w[$dynamicRef $recursiveRef].freeze

      # own and override are JSON Schemas, as Schema#json_schema holds them. label names the method.
      def initialize(own, override, label)
        @own = own
        @override = override
        @label = label
        @own_definitions = own["$defs"] || {}
        @definitions = override["$defs"] || {}
        @names = @definitions.to_h { |name, definition| [name, name_for(name, definition)] }
      end

      # The method's JSON Schema with the redeclared fields, and the definitions they use, in it. Raises
      # ConfigurationError for a field it doesn't have, or one whose type differs.
      def merged
        fields = @override["properties"] || {}
        check!(fields.keys)
        @added = {}
        json = @own.merge("properties" => (@own["properties"] || {}).merge(rename_in_each(fields)))
        @added.empty? ? json : json.merge("$defs" => @own_definitions.merge(@added))
      end

      private

      def check!(fields)
        missing = fields.find { |field| !@own["properties"]&.key?(field) }
        refuse!("the output schema has no field #{missing}") if missing

        types = Comparison.new(@own, @override) { |node| Schema.shape(node) }
        changed = fields.find { |field| !types.same?(@own["properties"][field], @override["properties"][field]) }
        return unless changed

        refuse!("#{changed} must keep its type in the output schema (a challenger changes a field's rules, never " \
                "its type)")
      end

      def refuse!(problem)
        raise ConfigurationError, "#{@label} output_schema_override: #{problem}"
      end

      # What a challenger's definition is called in the merged schema: its own name, which is the method's definition
      # when that says the same, or a new one when it doesn't.
      def name_for(name, definition)
        return name unless @own_definitions.key?(name)
        return name if Comparison.new(@own, @override).same?(@own_definitions[name], definition)

        taken = @own_definitions.keys | @definitions.keys
        new_name = "#{name}_redeclared"
        new_name += "_" while taken.include?(new_name)
        new_name
      end

      def rename_in_each(schemas) = schemas.transform_values { |schema| rename_in(schema) }

      # A copy of a schema whose references use the merged schema's names. Only keywords that hold schemas are walked,
      # as in Patterns: a "$ref" in an enum, or a field of that name, is data.
      def rename_in(schema)
        case schema
        when Array then schema.map { |item| rename_in(item) }
        when Hash then schema.to_h { |keyword, value| [keyword, rename_under(keyword, value)] }
        else schema
        end
      end

      def rename_under(keyword, value)
        if keyword == "$ref" then renamed_reference(value)
        elsif DYNAMIC_REFERENCES.include?(keyword) then keep_anchored(value)
        elsif Patterns::SCHEMA_MAPS.include?(keyword) && value.is_a?(Hash) then rename_in_each(value)
        elsif Patterns::SCHEMA_KEYWORDS.include?(keyword) then rename_in(value)
        else value
        end
      end

      def renamed_reference(reference)
        add_anchored unless reference == "#" || reference.start_with?("#/")
        name = Comparison.definition_name(reference)
        return reference unless @names.key?(name)

        add(name)
        root, keyword, own_name, *rest = reference.split("/")
        [root, keyword, own_name + @names[name].delete_prefix(name), *rest].join("/")
      end

      # Adds a definition a redeclared field uses, unless the method's own says the same.
      def add(name)
        new_name = @names[name]
        return if @own_definitions.key?(new_name) || @added.key?(new_name)

        definition = @definitions[name]
        if anchored?(definition)
          refuse!("the definition #{name} can't change, since the schema would name its #{ANCHORS.join(' or ')} twice")
        end

        @added[new_name] = nil # in place before the walk, which a recursive definition leads back here from
        @added[new_name] = rename_in(definition)
      end

      # A reference by anchor doesn't say which definition it leads into, so it counts as using each that has one.
      def keep_anchored(reference)
        add_anchored
        reference
      end

      def add_anchored
        @definitions.each { |name, definition| add(name) if anchored?(definition) }
      end

      def anchored?(node)
        case node
        when Array then node.any? { |item| anchored?(item) }
        when Hash then anchor?(node) || node.each_value.any? { |value| anchored?(value) }
        else false
        end
      end

      # A field of such a name holds a schema, never a String (or `true`, which is what `$recursiveAnchor` is).
      def anchor?(node) = node.values_at(*ANCHORS).any? { |name| name == true || name.is_a?(String) }
    end
  end
end
