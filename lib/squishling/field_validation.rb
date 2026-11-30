# frozen_string_literal: true

module Squishling
  # `validate:` on a top-level output_schema field: a callable run on that field's value after the schema check
  # (see OutputCheck), whose optional #description is appended to the field's description. Extended onto the schema
  # class an `output_schema do ... end` block is evaluated in; a prebuilt Schematist::Schema class can opt in with
  # `extend Squishling::FieldValidation`. The rules stay on the class, so the JSON schema holds no Ruby object.
  #
  #   output_schema do
  #     optional(:pattern, description: "Regex source, or null.", validate: PatternRule.new) { string }
  #     string :source_file, validate: ->(value, files:, **) { "must be an offered file" unless files.include?(value) }
  #   end
  #
  # Only a field of the schema itself takes `validate:`. Schematist builds nested blocks (object, array items, given)
  # without this module, so it refuses the keyword there, and `raw` has no description to extend.
  module FieldValidation
    BUILDERS = %i[string number integer boolean null object array tuple any_of one_of all_of none_of optional].freeze
    NESTED_MESSAGE = "validate: is only supported on top-level output_schema fields (not nested objects, array " \
                     "items, given blocks, or raw)"

    # A Schematist schema class for the block, with `validate:` enabled on its own fields.
    def self.create(&)
      schema_class = Class.new(Schematist::Schema) { extend FieldValidation }
      schema_class.class_eval(&)
      schema_class
    rescue ArgumentError => e
      # Schematist's own wording for a keyword its nested builders don't know (the nested-field specs and the
      # "doesn't swallow other ArgumentErrors" spec fail if an upgrade rewords it).
      raise ConfigurationError, NESTED_MESSAGE if e.message.include?("unknown keyword: :validate")

      raise
    end

    # field name (Symbol) => rule, for the fields that declared one.
    def squishling_field_validators = (@squishling_field_validators ||= {})

    BUILDERS.each do |builder|
      define_method(builder) do |name = nil, validate: nil, description: nil, **options, &block|
        description = FieldValidation.declare(self, name, validate, description) unless validate.nil?
        super(name, description:, **options, &block)
      end
    end

    # Records the rule and returns the field's description with the rule's own appended.
    def self.declare(schema_class, name, rule, description)
      raise ConfigurationError, "validate: needs a field name (`string :name, validate: rule`)" if name.nil?
      unless rule.respond_to?(:call)
        raise ConfigurationError,
          "validate: for #{name} must respond to call, got #{rule.inspect}"
      end

      schema_class.squishling_field_validators[name.to_sym] = rule
      [description, rule_description(rule)].compact.join(" ").then { |text| text.empty? ? nil : text }
    end

    def self.rule_description(rule)
      text = rule.description.to_s.strip if rule.respond_to?(:description)
      text unless text.nil? || text.empty?
    end
  end
end
