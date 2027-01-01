# frozen_string_literal: true

module Squishling
  class Schema
    # Checks every `pattern` and `patternProperties` key of a JSON Schema against ECMA-262 syntax, the one JSON Schema
    # specifies, which json_schemer applies through Schema::REGEXP_RESOLVER (its "ecma" resolver, with a timeout).
    # json_schemer compiles a pattern only when it parses that subschema (and one under $defs or a union can wait for
    # the first reply), so the schemas of the tree are walked here: an unsupported pattern fails when the schema is
    # built, and in Squishling.verify, never on a call.
    module Patterns
      # Keywords whose value is a map of names to schemas (or, in dependentRequired and the older dependencies, to lists
      # of names): a name in it is data, never a keyword, so a field called `pattern` is no pattern.
      SCHEMA_MAPS = (Schema::SCHEMA_MAPS + %w[dependentSchemas dependentRequired dependencies]).freeze
      # Keywords whose value is one schema, or a list of them.
      SCHEMA_KEYWORDS = %w[items prefixItems additionalItems additionalProperties unevaluatedItems unevaluatedProperties
                           contains propertyNames contentSchema not if then else allOf anyOf oneOf].freeze

      # What a pattern json_schemer can't compile raises.
      ERRORS = [JSONSchemer::InvalidEcmaRegexp, RegexpError].freeze

      RESOLVED = Hash.new # rubocop:disable Style/EmptyLiteral
      RESOLVED_LOCK = Mutex.new
      private_constant :RESOLVED, :RESOLVED_LOCK

      module_function

      # The Regexp json_schemer matches a `pattern` (or a `patternProperties` key) with: its ECMA-262 resolver's,
      # copied with a timeout (Guards.with_timeout: Guards::MATCH_TIMEOUT, or the app's `Regexp.timeout` when that is
      # shorter). Ruby matches most patterns in linear time, but a backreference defeats that, so a hostile reply
      # could otherwise hang the caller; a match that runs out of time raises Regexp::TimeoutError, which
      # Schema#validate turns into invalid output. json_schemer resolves a patternProperties key on every validation,
      # so a resolved pattern is kept (per timeout, so a changed one takes effect).
      def resolve(pattern)
        timeout = Guards.match_timeout
        RESOLVED_LOCK.synchronize do
          RESOLVED[[pattern, timeout]] ||= Guards.with_timeout(JSONSchemer::Schema::ECMA_REGEXP_RESOLVER.call(pattern))
        end
      end

      # Raises ConfigurationError for the first pattern that isn't supported ECMA-262 syntax, naming where it is.
      # The message holds only the pattern the developer wrote, never data. Only keywords that hold schemas are
      # walked: an extension keyword (`x-ui`), `$comment`, or a `default` is data, even one with a `pattern` key in it.
      # A $ref into one is the caller's to catch (see .refuse!), since json_schemer then compiles it as a schema.
      def check!(schema, path = "#")
        case schema
        when Hash then schema.each { |keyword, value| check_keyword!(keyword, value, path) }
        when Array then schema.each_with_index { |item, index| check!(item, "#{path}/#{index}") }
        end
      end

      def check_keyword!(keyword, value, path)
        here = "#{path}/#{keyword}"
        if keyword == "pattern" then check_pattern!(value, here)
        elsif keyword == "patternProperties" && value.is_a?(Hash) then check_pattern_properties!(value, here)
        elsif SCHEMA_MAPS.include?(keyword) && value.is_a?(Hash) then check_map!(value, here)
        elsif SCHEMA_KEYWORDS.include?(keyword) then check!(value, here)
        end
      end

      def check_pattern!(value, path)
        raise ConfigurationError, "output_schema pattern at #{path} must be a String" unless value.is_a?(String)

        compile!(value, path)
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
      rescue *ERRORS => e
        refuse!(e, "pattern #{pattern.inspect} at #{path}")
      end

      # The ConfigurationError for one of ERRORS. what names the pattern (the developer's own text, never data).
      def refuse!(error, what)
        raise ConfigurationError,
          "output_schema #{what} can't be used (#{error.message}); a JSON Schema pattern is an ECMA-262 regular " \
          "expression, which has no Ruby-only syntax such as (?i), \\A, \\h, or atomic groups"
      end
    end
  end
end
