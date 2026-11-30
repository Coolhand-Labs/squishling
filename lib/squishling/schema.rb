# frozen_string_literal: true

require "weakref"

module Squishling
  # Normalizes the supported output-schema forms into a JSON Schema, validates data against it,
  # and builds typed results.
  class Schema
    # Held weakly by the raw schema (a Schematist class, a Hash), so classes replaced by code reloading can be
    # collected along with their schemas. A Hash compares by content, which yields the same schema.
    CACHE = ObjectSpace::WeakKeyMap.new
    CACHE_LOCK = Mutex.new
    # What building a validator raises for a $ref (or $schema) it can't resolve. json_schemer's default resolver
    # refuses remote URIs, so none is fetched.
    REF_ERRORS = [
      JSONSchemer::UnknownRef, JSONSchemer::InvalidRefResolution, JSONSchemer::InvalidRefPointer, URI::InvalidURIError
    ].freeze

    # Conditional keywords (Schematist's `given` and `dependent`) that providers' strict modes don't support.
    # They're validated locally and kept out of the schema sent to the LLM.
    LOCAL_ONLY_KEYWORDS = %w[if then else dependentRequired dependentSchemas].freeze
    # Keywords whose value is a map of names to schemas: the names are data, never keywords to strip.
    SCHEMA_MAPS = %w[properties patternProperties $defs definitions].freeze
    # Keywords whose value is literal data, copied untouched.
    DATA_KEYWORDS = %w[enum const default examples].freeze
    # Keywords whose schemas json_schemer applies to the very value their own schema is applied to. Not those it always
    # applies on a condition (`then`, `else`, `dependentSchemas`), nor $dynamicRef and $recursiveRef, whose target
    # depends on how the schema was reached. See also #in_place.
    IN_PLACE_KEYWORDS = %w[$ref allOf anyOf oneOf not if].freeze
    UNION_KEYWORDS = %w[anyOf oneOf].freeze
    # Keywords that only hold schemas for a $ref to point at.
    DEFINITIONS_KEYWORDS = %w[$defs definitions].freeze

    class << self
      def for(raw)
        CACHE_LOCK.synchronize { CACHE[raw] ||= new(raw) }
      end

      # Deep-convert to plain JSON types (string keys), as the LLM would return them.
      def jsonify(value)
        JSON.parse(JSON.generate(value))
      end

      # Whether two results of a schema hold exactly the same data, whichever path built them (a typed result is
      # compared by its to_h; a schema that isn't an object returns bare JSON values).
      def same?(first, second)
        plain(first) == plain(second)
      end

      # A result as plain JSON data: a typed result by its to_h, a bare JSON value as itself, then round-tripped
      # through JSON (string keys). DisagreementError#raw unwraps the same way but skips the round trip.
      def plain(value)
        jsonify(Result.deep_to_h(value))
      end
    end

    # The payload handed to the adapter (Adapter::Request#schema): always strict, without LOCAL_ONLY_KEYWORDS.
    attr_reader :llm_schema
    # The full JSON Schema used for validation and result typing.
    attr_reader :json_schema
    # The Data class results are built as, or nil when the schema isn't an object with properties.
    attr_reader :result_class

    def initialize(raw)
      hash = self.class.jsonify(to_hash(raw))
      wrapped = wrapped?(hash)
      body = wrapped ? hash["schema"] : hash

      # Same precedence RubyLLM 2.0 uses: a top-level strict flag wins over one inside the schema.
      strict = hash.key?("strict") ? hash["strict"] : body["strict"]
      raise ConfigurationError, "Squishling only supports strict output schemas (got strict: false)" if strict == false

      @json_schema = body.except("strict")
      @llm_schema = {
        "name" => hash["name"] || body["title"],
        "description" => hash["description"] || body["description"],
        "schema" => provider_schema(@json_schema),
        "strict" => true
      }.compact
      @validator = validator_for(@json_schema)
      @validators_source = validators_source_of(raw.is_a?(Class) ? raw : raw.class)
      # Built now so a property name the result can't take fails here, not on the first response.
      @result_class = Result.build(@validator)
    end

    # field name (Symbol) => rule, from the `validate:` options of the output_schema's fields (see FieldValidation).
    # Read from the schema class when asked, never held here: a rule is a closure that holds the schema class, and this
    # Schema is the value of a cache keyed weakly by that class, so holding it would keep the class alive.
    def field_validators
      source = @validators_source
      source&.weakref_alive? ? source.squishling_field_validators : {}
    end

    # How much of a JSON pointer an error message keeps: the pointer can hold a key the model chose.
    POINTER_LIMIT = 100

    def validate(data)
      errors = @validator.validate(data).map { |error| readable(error) }
      # A raw Hash schema's type can be a union that includes "object" (a bare `properties` is refused at build);
      # the typed result is built from a Hash, so anything else is invalid output rather than a NoMethodError.
      errors.empty? && result_class && !data.is_a?(Hash) ? ["root must be an object"] : errors
    end

    def build(data, squished:)
      result_class ? result_class.from_h(data, squished:) : data
    end

    private

    # The error's message, with the JSON pointer it quotes (`/h/key`, which can hold a key the model chose, even a
    # long one or one with a newline, a bidi override, or a backtick in it) kept to one line and POINTER_LIMIT
    # characters. The rest of the message is the schema's own text (an enum's values, the required fields), so it is
    # left whole: the model needs it to fix its answer.
    def readable(error)
      message = error["error"]
      pointer = error["data_pointer"].to_s
      return message if pointer.empty?

      safe = pointer.gsub(/[[:space:]\p{Cc}\p{Cf}]+/, " ")
      safe = "#{safe[0, POINTER_LIMIT - 1]}…" if safe.length > POINTER_LIMIT
      return message if safe == pointer

      message.include?(pointer) ? message.sub(pointer) { safe } : "schema error at `#{safe}`"
    end

    # A weak reference to the schema class when it extends FieldValidation (an instance's class counts), else nil.
    def validators_source_of(schema_class)
      WeakRef.new(schema_class) if schema_class.respond_to?(:squishling_field_validators)
    end

    # The json_schemer validator, with every $ref resolved now, so one that points nowhere (a remote URI, a missing
    # $defs entry) fails at build and in Squishling.verify, not on the first response.
    def validator_for(json_schema)
      validator = JSONSchemer.schema(json_schema)
      resolve_refs!(validator, {}.compare_by_identity)
      refuse_endless!(validator)
      validator
    rescue *REF_ERRORS => e
      raise ConfigurationError, "output_schema has a $ref that can't be resolved (#{e.message}); " \
                                "only references within the schema are supported"
    end

    # Walks the parsed schema (json_schemer's Schema#parsed and Keyword#ref_schema) and into each target a $ref
    # resolves to, so a reference inside a subschema kept under any keyword is checked too. seen stops cycles.
    def resolve_refs!(schema, seen)
      return if seen.key?(schema)

      seen[schema] = true
      targets(schema.parsed).each { |target| resolve_refs!(target, seen) }
    end

    # Refuses a schema that leads back to itself while still checking the same value (a $ref to itself, or through
    # nothing but unions): json_schemer would recurse until the stack overflows, after the request was paid for. A
    # property or an item is another value, so recursion there is fine. A definition that nothing refers to is never
    # applied, so it isn't checked.
    def refuse_endless!(validator)
      checked = {}.compare_by_identity
      pending = [validator]
      follow_in_place(pending.pop, checked, {}.compare_by_identity, pending) until pending.empty?
    end

    # chain holds the schemas being applied to one value. Those of its properties and items wait in pending, rather
    # than being followed from here, so the depth of the recursion is that of one chain.
    def follow_in_place(schema, checked, chain, pending)
      endless!(schema) if chain.key?(schema)
      return if checked.key?(schema)

      chain[schema] = true
      in_place = in_place(schema.parsed)
      targets(in_place).each { |target| follow_in_place(target, checked, chain, pending) }
      chain.delete(schema)
      checked[schema] = true
      pending.concat(targets(schema.parsed.except(*DEFINITIONS_KEYWORDS, *in_place.keys)))
    end

    # The keywords that apply their schemas to the same value whatever it is. In an OpenAPI dialect, a discriminator
    # picks the union's branch by the value (elsewhere json_schemer doesn't know the keyword, and it changes nothing).
    def in_place(keywords)
      discriminator = keywords["discriminator"]
      unconditional = discriminator.nil? || discriminator.is_a?(JSONSchemer::Schema::UNKNOWN_KEYWORD_CLASS)
      keywords.slice(*(unconditional ? IN_PLACE_KEYWORDS : IN_PLACE_KEYWORDS - UNION_KEYWORDS))
    end

    def endless!(schema)
      raise ConfigurationError,
        "output_schema leads back to itself at ##{schema.schema_pointer} without reaching a property or an item, so " \
        "checking an output against it would never end"
    end

    # The Schema objects that parsed keywords lead to: the targets of their references, and those directly under them.
    def targets(keywords)
      keywords.each_value.flat_map do |keyword|
        referenced = keyword.respond_to?(:ref_schema) ? [keyword.ref_schema] : []
        referenced + subschemas(keyword.parsed)
      end
    end

    # The Schema objects directly under a parsed keyword: itself, in a list, or in a map of names.
    def subschemas(parsed)
      case parsed
      when JSONSchemer::Schema then [parsed]
      when Array then parsed.grep(JSONSchemer::Schema)
      when Hash then parsed.values.grep(JSONSchemer::Schema)
      else []
      end
    end

    def to_hash(raw)
      case raw
      when Hash then raw
      when Class
        raise ConfigurationError, "#{raw} is not a Schematist::Schema" unless raw <= Schematist::Schema

        raw.new.to_json_schema
      else
        return raw.to_json_schema if raw.respond_to?(:to_json_schema)

        raise ConfigurationError, "Unsupported output_schema: #{raw.inspect}"
      end
    end

    # A copy of the schema without the conditional keywords. An allOf made only of conditionals (how
    # Schematist emits several `given` blocks) goes too.
    def provider_schema(node)
      case node
      when Array then node.map { |item| provider_schema(item) }
      when Hash
        copy = node.each_with_object({}) do |(key, value), stripped|
          next if LOCAL_ONLY_KEYWORDS.include?(key)

          stripped[key] =
            if DATA_KEYWORDS.include?(key)
              value
            elsif SCHEMA_MAPS.include?(key) && value.is_a?(Hash)
              value.transform_values { |schema| provider_schema(schema) }
            else
              provider_schema(value)
            end
        end
        without_conditional_all_of(copy, node)
      else node
      end
    end

    def without_conditional_all_of(copy, original)
      return copy unless original["allOf"].is_a?(Array)

      kept = copy["allOf"].zip(original["allOf"]).reject { |_, branch| conditional_only?(branch) }.map(&:first)
      kept.empty? ? copy.except("allOf") : copy.merge("allOf" => kept)
    end

    def conditional_only?(branch)
      branch.is_a?(Hash) && branch.any? && (branch.keys - LOCAL_ONLY_KEYWORDS - %w[description $comment]).empty?
    end

    # Some schema objects emit a { name:, description:, schema: {...} } wrapper instead of a bare schema.
    def wrapped?(hash)
      hash["schema"].is_a?(Hash) && !hash.key?("type") && !hash.key?("properties")
    end
  end
end
