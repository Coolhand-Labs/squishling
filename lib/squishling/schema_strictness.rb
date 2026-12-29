# frozen_string_literal: true

module Squishling
  # Checks that an output schema is strict where Squishling relies on it: every object schema that declares `properties`
  # lists all of them in `required` and sets `additionalProperties: false`, so "not provided" can only be a nullable
  # field and a result never holds a missing key or drops an extra one. The DSL always emits this; a raw Hash schema has
  # to say it. Run on the schema as sent to the provider (without the local-only conditional keywords), over the root,
  # every nested property, `items`, `$defs`/`definitions`, `anyOf`/`oneOf`/`allOf` branch, and every `$ref` target
  # inside the document. Objects with no `properties` (a free-form map) aren't covered.
  class SchemaStrictness
    # Keywords whose value is a map of names to schemas.
    MAPS = %w[properties patternProperties $defs definitions dependencies].freeze
    # Keywords whose value is one schema.
    SINGLE = %w[items additionalProperties additionalItems not contains propertyNames unevaluatedItems
                unevaluatedProperties].freeze
    # Keywords whose value is a list of schemas (`items` too, in an older draft's tuple form).
    LISTS = %w[allOf anyOf oneOf prefixItems items].freeze
    private_constant :MAPS, :SINGLE, :LISTS

    # Raises ConfigurationError naming each place that isn't strict (by JSON path) and what it lacks, never a value.
    def self.check!(schema)
      problems = new(schema).problems
      return if problems.empty?

      raise ConfigurationError,
        "output_schema isn't strict: #{problems.join('; ')}. Every object with `properties` must list all of them in " \
        "`required` and set `additionalProperties: false`; express \"not provided\" as a nullable field " \
        "(`type: [\"string\", \"null\"]`), not a missing key"
    end

    def initialize(schema)
      @root = schema
      @seen = {}
      @problems = []
    end

    def problems
      visit(@root, "#")
      @problems
    end

    private

    def visit(node, path)
      return unless node.is_a?(Hash) && !@seen[path]

      @seen[path] = true
      check_object(node, path) if node["properties"].is_a?(Hash)
      follow(node["$ref"])
      children(node, path)
    end

    def check_object(node, path)
      missing = node["properties"].keys - (node["required"].is_a?(Array) ? node["required"] : [])
      @problems << "#{path} doesn't list #{missing.join(', ')} in `required`" unless missing.empty?
      unless node["additionalProperties"] == false
        @problems << "#{path} must set `additionalProperties: false` (#{extras(node)})"
      end
      @problems << "#{path} must not use `patternProperties` next to `properties`" if node.key?("patternProperties")
    end

    def extras(node)
      return "it is absent" unless node.key?("additionalProperties")

      node["additionalProperties"] == true ? "it is true" : "it isn't false"
    end

    def children(node, path)
      MAPS.each { |key| in_map(node[key], path, key) }
      SINGLE.each { |key| visit(node[key], join(path, key)) }
      LISTS.each { |key| in_list(node[key], path, key) }
    end

    def in_map(value, path, key)
      value.each { |name, sub| visit(sub, join(path, key, name)) } if value.is_a?(Hash)
    end

    def in_list(value, path, key)
      value.each_with_index { |sub, index| visit(sub, join(path, key, index)) } if value.is_a?(Array)
    end

    # A local reference's target is checked wherever it sits in the document, even outside the keywords walked above.
    # It is visited under its canonical path, so a reference spelled with escapes and the walk reach it as one place.
    def follow(ref)
      return unless ref.is_a?(String) && ref.start_with?("#/")

      decoded = decode(ref.delete_prefix("#/")) or return
      tokens = decoded.split("/", -1).map { |token| unescape(token) }
      target = tokens.reduce(@root) { |node, token| node && step(node, token) }
      visit(target, join("#", *tokens))
    end

    # Decoded as json_schemer does, form decoding included (a "+" is a space), so the target checked here is the one the
    # validator finds. A malformed escape is the validator's to refuse when the schema is built.
    def decode(text)
      URI.decode_www_form_component(text)
    rescue ArgumentError
      nil
    end

    def step(node, token)
      case node
      when Hash then node[token]
      when Array then token.match?(/\A\d+\z/) ? node[token.to_i] : nil
      end
    end

    def unescape(token) = token.gsub("~1", "/").gsub("~0", "~")

    # The JSON pointer (with its leading #) of a child, escaped the way a $ref writes it, so a followed reference and a
    # walk that reach the same schema are one place.
    def join(path, *tokens)
      tokens.reduce(path) { |acc, token| "#{acc}/#{token.to_s.gsub('~', '~0').gsub('/', '~1')}" }
    end
  end
end
