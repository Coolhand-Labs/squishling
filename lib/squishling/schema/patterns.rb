# frozen_string_literal: true

module Squishling
  class Schema
    # Checks every `pattern` and `patternProperties` key of a JSON Schema against ECMA-262 syntax, the one JSON Schema
    # specifies, which json_schemer applies when it is given `regexp_resolver: "ecma"` (see Schema::REGEXP_RESOLVER).
    # json_schemer compiles a pattern only when it parses that subschema (and one under $defs or a union can wait for
    # the first reply), so the whole tree is walked here: an unsupported pattern fails when the schema is built, and in
    # Squishling.verify, never on a call.
    module Patterns
      # Keywords whose value is a map of names to schemas (or, in dependentRequired and the older dependencies, to lists
      # of names): a name in it is data, never a keyword, so a field called `pattern` is no pattern.
      SCHEMA_MAPS = (Schema::SCHEMA_MAPS + %w[dependentSchemas dependentRequired dependencies]).freeze
      # Keywords whose value is literal data, never a schema.
      DATA_KEYWORDS = Schema::DATA_KEYWORDS

      module_function

      # Raises ConfigurationError for the first pattern that isn't supported ECMA-262 syntax, naming where it is.
      # The message holds only the pattern the developer wrote, never data.
      def check!(schema, path = "#")
        case schema
        when Hash then schema.each { |keyword, value| check_keyword!(keyword, value, path) }
        when Array then schema.each_with_index { |item, index| check!(item, "#{path}/#{index}") }
        end
      end

      # Any keyword not known to hold data is walked, those json_schemer doesn't know included: a $ref can point into
      # one, and Schema#resolve_refs! follows it the same way.
      def check_keyword!(keyword, value, path)
        here = "#{path}/#{keyword}"
        if keyword == "pattern" then check_pattern!(value, here)
        elsif keyword == "patternProperties" && value.is_a?(Hash) then check_pattern_properties!(value, here)
        elsif SCHEMA_MAPS.include?(keyword) && value.is_a?(Hash) then check_map!(value, here)
        elsif !DATA_KEYWORDS.include?(keyword) then check!(value, here)
        end
      end

      # A `pattern` keyword is a String; a Hash is a name in a map json_schemer doesn't know, walked as a schema.
      def check_pattern!(value, path)
        case value
        when String then compile!(value, path)
        when Hash then check!(value, path)
        else raise ConfigurationError, "output_schema pattern at #{path} must be a String"
        end
      end

      def check_pattern_properties!(map, path)
        map.each_key { |pattern| compile!(pattern, path) }
        check_map!(map, path)
      end

      def check_map!(map, path)
        map.each { |name, schema| check!(schema, "#{path}/#{name}") }
      end

      def compile!(pattern, path)
        JSONSchemer::Schema::ECMA_REGEXP_RESOLVER.call(pattern)
      rescue JSONSchemer::InvalidEcmaRegexp, RegexpError => e
        raise ConfigurationError,
          "output_schema pattern #{pattern.inspect} at #{path} isn't a valid ECMA-262 regular expression " \
          "(#{e.message}); JSON Schema patterns can't use Ruby-only syntax such as (?i), \\A, \\h, or " \
          "atomic groups"
      end
    end
  end
end
