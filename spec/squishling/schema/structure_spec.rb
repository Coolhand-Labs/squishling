# frozen_string_literal: true

require "squishling/testing"
require_relative "../../support/strict_schema"

RSpec.describe Squishling::Schema::Structure do
  include Squishling::Testing::RSpec
  include StrictSchema

  def build(raw) = Squishling::Schema.new(raw)

  # An object with one property, v, made strict (see StrictSchema) so only the malformed keyword is at fault.
  def with_property(property, extra = {})
    strict({ "type" => "object", "properties" => { "v" => property } }.merge(extra))
  end

  # Without StrictSchema, which would follow a cycle forever.
  def holding(property) = { "type" => "object", "properties" => { "v" => property } }

  def refusal_of(raw)
    build(raw)
    nil
  rescue Squishling::ConfigurationError => e
    e.message
  end

  describe "a keyword of the wrong shape" do
    {
      "prefixItems that isn't a list" => [{ "type" => "array", "prefixItems" => "x" }, "#/properties/v/prefixItems"],
      "properties that isn't a map" => [{ "type" => "object", "properties" => "x" }, "#/properties/v/properties"],
      "properties that is a list" => [{ "type" => "object", "properties" => [] }, "#/properties/v/properties"],
      "a property that isn't a schema" => [{ "type" => "object", "properties" => { "b" => 5 } },
                                           "#/properties/v/properties/b"],
      "items that is a number" => [{ "type" => "array", "items" => 5 }, "#/properties/v/items"],
      "items that is null" => [{ "type" => "array", "items" => nil }, "#/properties/v/items"],
      "an item list entry that isn't a schema" => [{ "type" => "array", "items" => ["x"] }, "#/properties/v/items/0"],
      "anyOf that isn't a list" => [{ "anyOf" => "x" }, "#/properties/v/anyOf"],
      "oneOf that is a number" => [{ "oneOf" => 5 }, "#/properties/v/oneOf"],
      "allOf that is one schema" => [{ "allOf" => { "type" => "string" } }, "#/properties/v/allOf"],
      "a union branch that isn't a schema" => [{ "anyOf" => [{ "type" => "string" }, 5] }, "#/properties/v/anyOf/1"],
      "$defs that isn't a map" => [{ "type" => "string", "$defs" => "x" }, "#/properties/v/$defs"],
      "a definition that isn't a schema" => [{ "type" => "string", "definitions" => { "d" => 5 } },
                                             "#/properties/v/definitions/d"],
      "not that is a number" => [{ "not" => 5 }, "#/properties/v/not"],
      "contains that is a number" => [{ "type" => "array", "contains" => 5 }, "#/properties/v/contains"],
      "if that is a number" => [{ "if" => 5, "then" => { "type" => "string" } }, "#/properties/v/if"],
      "required that isn't a list" => [{ "type" => "object", "required" => "x" }, "#/properties/v/required"],
      "enum that isn't a list" => [{ "type" => "string", "enum" => "x" }, "#/properties/v/enum"],
      "type that is a number" => [{ "type" => 5 }, "#/properties/v/type"],
      "minItems that isn't a number" => [{ "type" => "array", "minItems" => "x", "items" => { "type" => "string" } },
                                         "#/properties/v/minItems"],
      "patternProperties that isn't a map" => [{ "type" => "object", "patternProperties" => "x" },
                                               "#/properties/v/patternProperties"],
      "dependentRequired that isn't a map of lists" => [{ "type" => "object", "dependentRequired" => { "a" => "b" } },
                                                        "#/properties/v/dependentRequired"],
      "a $ref that isn't a String" => [{ "$ref" => 5 }, "#/properties/v/$ref"],
      "additionalProperties that is a String" => [{ "type" => "object", "additionalProperties" => "x" },
                                                  "#/properties/v/additionalProperties"],
      "unevaluatedProperties that is a number" => [{ "type" => "object", "unevaluatedProperties" => 5 },
                                                   "#/properties/v/unevaluatedProperties"],
      "propertyNames that is a number" => [{ "type" => "object", "propertyNames" => 5 },
                                           "#/properties/v/propertyNames"],
      "contentSchema that is a number" => [{ "type" => "string", "contentSchema" => 5 },
                                           "#/properties/v/contentSchema"],
      "dependentSchemas that is a number" => [{ "type" => "object", "dependentSchemas" => 5 },
                                              "#/properties/v/dependentSchemas"],
      "maxContains that is a String" => [{ "type" => "array", "contains" => {}, "maxContains" => "x" },
                                         "#/properties/v/maxContains"],
      "an exclusiveMaximum that is a list" => [{ "type" => "number", "exclusiveMaximum" => [] },
                                               "#/properties/v/exclusiveMaximum"],
      "an $anchor that isn't a String" => [{ "type" => "string", "$anchor" => 5 }, "#/properties/v/$anchor"],
      "a $recursiveRef that isn't a String" => [{ "$recursiveRef" => 5 }, "#/properties/v/$recursiveRef"],
      "a contentEncoding that isn't a String" => [{ "type" => "string", "contentEncoding" => 5 },
                                                  "#/properties/v/contentEncoding"],
      "an $id that isn't a String" => [{ "type" => "string", "$id" => 5 }, "#/properties/v/$id"],
      "a $dynamicRef that isn't a String" => [{ "$dynamicRef" => 5 }, "#/properties/v/$dynamicRef"],
      "dependencies that isn't a map" => [{ "type" => "object", "dependencies" => "x" }, "#/properties/v/dependencies"],
      "a dependency that is neither a schema nor a list of names" =>
        [{ "type" => "object", "dependencies" => { "a" => 5 } }, "#/properties/v/dependencies/a"],
      "an exclusiveMinimum that is a String" => [{ "type" => "number", "exclusiveMinimum" => "1" },
                                                 "#/properties/v/exclusiveMinimum"]
    }.each do |name, (property, path)|
      it "refuses #{name} with a ConfigurationError naming its path" do
        expect(refusal_of(with_property(property))).to include("isn't a well-formed JSON Schema", path)
      end
    end

    it "refuses it at the root" do
      expect(refusal_of({ "type" => "object", "properties" => "x" })).to include("#/properties must be an object")
    end

    it "refuses it deep in the schema" do
      broken = { "anyOf" => [{ "type" => "null" }, { "type" => "array", "prefixItems" => "x" }] }
      deep = with_property({ "type" => "array", "items" => { "type" => "object", "properties" => { "w" => broken } } })

      expect(refusal_of(deep)).to include("#/properties/v/items/properties/w/anyOf/1/prefixItems must be a list")
    end

    it "refuses it under $defs, where nothing may refer to it" do
      unused = { "type" => "array", "prefixItems" => "x" }
      raw = with_property({ "type" => "string" }, "$defs" => { "unused" => unused })

      expect(refusal_of(raw)).to include("#/$defs/unused/prefixItems")
    end

    it "refuses it in a schema wrapped as { name:, schema: }" do
      expect(refusal_of({ "name" => "w", "schema" => with_property({ "type" => "array", "items" => 5 }) }))
        .to include("#/properties/v/items")
    end

    it "names every place, not only the first" do
      message = refusal_of(with_property({ "type" => "array", "items" => 5, "prefixItems" => "x" }))

      expect(message).to include("#/properties/v/items", "#/properties/v/prefixItems")
    end

    it "never repeats the value" do
      message = refusal_of(with_property({ "type" => "array", "prefixItems" => "super-secret-value" }))

      expect(message).to include("#/properties/v/prefixItems")
      expect(message).not_to include("super-secret-value")
    end

    it "is raised at build, not on the first reply" do
      expect { build(with_property({ "type" => "array", "items" => 5 })) }.to raise_error(Squishling::ConfigurationError)
    end
  end

  describe "what is left alone" do
    it "accepts boolean schemas" do
      raw = with_property({ "type" => "array", "prefixItems" => [{ "type" => "string" }, true], "items" => false })

      expect(build(raw).validate({ "v" => ["a", 1] })).to be_empty
    end

    it "accepts the older drafts' list form of items" do
      raw = with_property({ "type" => "array", "items" => [{ "type" => "string" }, { "type" => "integer" }] })

      expect { build(raw) }.not_to raise_error
    end

    it "accepts a property named after a keyword" do
      named = { "items" => { "type" => "string" }, "properties" => { "type" => "string" } }
      raw = { "type" => "object", "properties" => named, "required" => named.keys, "additionalProperties" => false }

      expect(build(raw).validate({ "items" => "a", "properties" => "b" })).to be_empty
    end

    it "accepts draft 4's boolean exclusiveMinimum and exclusiveMaximum" do
      raw = with_property({ "$schema" => "http://json-schema.org/draft-04/schema#", "type" => "number",
                            "minimum" => 1, "exclusiveMinimum" => true, "maximum" => 5, "exclusiveMaximum" => false })

      expect(build(raw).validate({ "v" => 1 })).not_to be_empty
      expect(build(raw).validate({ "v" => 2 })).to be_empty
    end

    it "accepts dependencies in both of its forms" do
      raw = with_property({ "type" => "object", "dependencies" => { "a" => ["b"], "b" => { "required" => ["c"] } } })

      expect { build(raw) }.not_to raise_error
    end

    it "accepts type as a list, and data kept under enum, const, default, examples and an extension keyword" do
      data = { "items" => 5, "properties" => "x" }
      raw = with_property({ "type" => %w[string null], "enum" => ["a", nil, data], "default" => data,
                            "examples" => [data], "x-ui" => data })

      expect { build(raw) }.not_to raise_error
    end
  end

  describe "a keyword Structure doesn't check" do
    it "is a ConfigurationError with only the class of what json_schemer raised, never its message" do
      message = refusal_of(with_property({ "type" => "string", "$vocabulary" => 5 }))

      expect(message).to include("wrong kind for JSON Schema (NoMethodError)")
      expect(message).not_to include("undefined method")
    end
  end

  describe "a content keyword json_schemer doesn't know" do
    %w[contentEncoding contentMediaType].each do |keyword|
      it "refuses #{keyword} in a property, a union branch, and a definition, with only the error's class" do
        content = { "type" => "string", keyword => "secret-x" }
        messages = [
          with_property(content),
          with_property({ "anyOf" => [content, { "type" => "null" }] }),
          with_property({ "type" => "string" }, "$defs" => { "d" => content })
        ].map { |raw| refusal_of(raw) }

        expect(messages).to all(include("contentEncoding or contentMediaType that isn't supported (JSONSchemer::Unknown"))
        expect(messages.join).not_to include("secret-x")
      end
    end

    it "accepts the ones json_schemer knows" do
      raw = with_property({ "type" => "string", "contentEncoding" => "base64",
                            "contentMediaType" => "application/json" })

      expect { build(raw) }.not_to raise_error
    end
  end

  describe "a raw schema without a JSON form" do
    it "refuses a Hash that contains itself, naming the path where it loops" do
      node = { "type" => "object" }
      node["properties"] = { "child" => node }

      expect(refusal_of(holding(node))).to eq("output_schema contains itself at #/properties/v/properties/child")
    end

    it "refuses a list that contains itself" do
      branches = [{ "type" => "string" }]
      branches << { "anyOf" => branches }

      expect(refusal_of(holding({ "anyOf" => branches })))
        .to eq("output_schema contains itself at #/properties/v/anyOf/1/anyOf")
    end

    it "accepts one Hash used in two places" do
      shared = { type: "string" }
      raw = { type: "object", properties: { a: shared, b: shared }, required: %w[a b], additionalProperties: false }

      expect { build(raw) }.not_to raise_error
    end

    it "refuses one nested deeper than JSON allows" do
      deep = 120.times.inject({ "type" => "string" }) { |schema, _| { "anyOf" => [schema] } }

      expect(refusal_of(with_property(deep))).to include("nested too deeply", "JSON::NestingError")
    end
  end

  describe "a $ref's target outside where schemas are kept" do
    def pointing_at(target)
      with_property({ "$ref" => "#/x-data/target" }, "x-data" => { "target" => target })
    end

    it "refuses a target json_schemer would fail on at validation" do
      expect(refusal_of(pointing_at({ "type" => "array", "items" => 5 }))).to include("#/x-data/target/items")
    end

    it "refuses a target json_schemer can't even parse, without its message" do
      message = refusal_of(pointing_at({ "type" => "array", "prefixItems" => "x" }))

      expect(message).to include("wrong kind for JSON Schema (NoMethodError)")
      expect(message).not_to include("undefined method")
    end
  end

  describe "Squishling.verify" do
    def verified(raw)
      klass = Class.new do
        include Squishling

        squishling model: "small"
        purpose "Name the page."
        output_schema raw
      end
      fake = fake_squishling
      report = Squishling.verify(klass)
      expect(fake.requests).to be_empty
      report
    end

    it "reports a malformed schema, naming its path" do
      report = verified(with_property({ "type" => "array", "prefixItems" => "x" }))

      expect(report).not_to be_ok
      expect(report.problems.map(&:message).join).to include("#/properties/v/prefixItems must be a list of schemas")
    end

    it "reports an unknown content keyword and a schema that contains itself" do
      cyclic = { "type" => "object" }
      cyclic["properties"] = { "child" => cyclic }
      reports = [with_property({ "type" => "string", "contentEncoding" => "x" }), holding(cyclic)].map do |raw|
        verified(raw)
      end

      expect(reports.map(&:ok?)).to all(be(false))
      expect(reports.flat_map(&:problems).map(&:message).join)
        .to include("JSONSchemer::UnknownContentEncoding", "contains itself at #/properties/v/properties/child")
    end

    it "reports one nested in $defs" do
      report = verified(with_property({ "type" => "string" }, "$defs" => { "d" => { "properties" => "x" } }))

      expect(report.problems.map(&:message).join).to include("#/$defs/d/properties")
    end
  end

  describe "the schemas Schematist builds" do
    it "pass" do
      klass = Class.new do
        include Squishling

        squishling model: "small"
        purpose "List things."
        output_schema do
          string :name, enum: %w[a b]
          array :tags, min_items: 1 do
            string
          end
          optional(:note) { string }
          object :home do
            string :city
          end
        end
      end

      expect { Squishling::Schema.for(klass.output_schema) }.not_to raise_error
    end
  end
end
