# frozen_string_literal: true

RSpec.describe Squishling::SchemaStrictness do
  let(:strict_object) do
    { "type" => "object", "properties" => { "a" => { "type" => "string" }, "n" => { "type" => "integer" } },
      "required" => %w[a n], "additionalProperties" => false }
  end

  def build(raw) = Squishling::Schema.new(raw)

  def refusal_of(raw)
    build(raw)
    nil
  rescue Squishling::ConfigurationError => e
    e.message
  end

  def root_with(property)
    { "type" => "object", "properties" => { "p" => property }, "required" => ["p"], "additionalProperties" => false }
  end

  describe "a raw schema that isn't strict" do
    before do
      Squishling::ClassRegistry.reset!
      Squishling.config.adapter = FakeAdapter.new
    end

    it "refuses an object that lists no required keys, so `{}` would validate" do
      raw = strict_object.except("required")

      expect { build(raw) }
        .to raise_error(Squishling::ConfigurationError, /isn.t strict: # doesn.t list a, n in `required`/)
    end

    it "refuses an object that lists only some of its properties, naming the missing one" do
      message = refusal_of(strict_object.merge("required" => ["a"]))

      expect(message).to include("# doesn't list n in `required`")
      expect(message).not_to include("doesn't list a")
    end

    it "refuses `required` that isn't a list" do
      expect { build(strict_object.merge("required" => "a")) }
        .to raise_error(Squishling::ConfigurationError, %r{#/required must be a list of Strings})
    end

    it "refuses an object without additionalProperties, so extra keys would be dropped silently" do
      expect(refusal_of(strict_object.except("additionalProperties")))
        .to include("# must set `additionalProperties: false` (it is absent)")
    end

    it "refuses additionalProperties: true" do
      expect(refusal_of(strict_object.merge("additionalProperties" => true)))
        .to include("# must set `additionalProperties: false` (it is true)")
    end

    it "refuses additionalProperties given as a schema" do
      expect(refusal_of(strict_object.merge("additionalProperties" => { "type" => "string" })))
        .to include("# must set `additionalProperties: false` (it isn't false)")
    end

    it "refuses patternProperties next to properties, which allow keys the result would drop" do
      raw = strict_object.merge("patternProperties" => { "^x-" => { "type" => "string" } })

      expect(refusal_of(raw)).to include("# must not use `patternProperties` next to `properties`")
    end

    it "reports both problems of one object, and every object that has one" do
      lax = { "type" => "object", "properties" => { "x" => { "type" => "string" } } }
      message = refusal_of(root_with(lax).except("required"))

      expect(message).to include("# doesn't list p in `required`", "#/properties/p doesn't list x in `required`",
        "#/properties/p must set `additionalProperties: false`")
    end

    it "refuses a nested object, by its path" do
      lax = strict_object.except("additionalProperties")

      message = refusal_of(root_with(lax))

      expect(message).to include("#/properties/p must set `additionalProperties: false` (it is absent)")
      expect(message).not_to include("# must")
    end

    it "refuses the items of an array, by its path" do
      lax = strict_object.except("required")

      expect(refusal_of(root_with({ "type" => "array", "items" => lax })))
        .to include("#/properties/p/items doesn't list a, n in `required`")
    end

    it "refuses an object in $defs, and one in definitions, that nothing refers to" do
      lax = strict_object.except("required")

      expect(refusal_of(strict_object.merge("$defs" => { "thing" => lax })))
        .to include("#/$defs/thing doesn't list a, n in `required`")
      expect(refusal_of(strict_object.merge("definitions" => { "thing" => lax })))
        .to include("#/definitions/thing doesn't list a, n in `required`")
    end

    it "refuses an object a $ref leads to" do
      raw = root_with({ "$ref" => "#/$defs/thing" }).merge("$defs" => { "thing" => strict_object.except("required") })

      expect(refusal_of(raw)).to include("#/$defs/thing doesn't list a, n in `required`")
    end

    it "refuses an object a $ref leads to wherever it is kept, even under a keyword that isn't a schema keyword" do
      raw = root_with({ "$ref" => "#/components/thing" })
        .merge("components" => { "thing" => strict_object.except("additionalProperties") })

      expect(refusal_of(raw)).to include("#/components/thing must set `additionalProperties: false`")
    end

    it "refuses an object under an older draft's dependencies" do
      raw = strict_object.merge("dependencies" => { "a" => strict_object.except("required"), "n" => ["a"] })

      expect(refusal_of(raw)).to include("#/dependencies/a doesn't list a, n in `required`")
    end

    it "refuses an object in a union, whichever way it is written" do
      lax = strict_object.except("required")

      %w[anyOf oneOf allOf].each do |keyword|
        expect(refusal_of(root_with({ keyword => [{ "type" => "null" }, lax] })))
          .to include("#/properties/p/#{keyword}/1 doesn't list a, n in `required`")
      end
    end

    it "refuses an object in the branch of an optional field" do
      expect(refusal_of(root_with({ "anyOf" => [strict_object.except("required"), { "type" => "null" }] })))
        .to include("#/properties/p/anyOf/0 doesn't list a, n in `required`")
    end

    it "refuses the object a schema wrapper holds, and one written with symbol keys" do
      expect(refusal_of({ name: "x", schema: strict_object.except("required"), strict: true }))
        .to include("# doesn't list a, n in `required`")
      expect(refusal_of({ type: "object", properties: { a: { type: "string" } }, required: [] }))
        .to include("# doesn't list a in `required`", "# must set `additionalProperties: false`")
    end

    it "reports an object once when a $ref spells its path with escapes" do
      lax = strict_object.except("required")
      raw = root_with({ "$ref" => "#/$defs/a~1b%20c" }).merge("$defs" => { "a/b c" => lax })
      message = refusal_of(raw)

      expect(message.scan("doesn't list a, n in `required`").size).to eq(1)
      expect(message).to include("#/$defs/a~1b c doesn't list")
    end

    it "follows a $ref the way json_schemer decodes it, so a + is a space" do
      lax = strict_object.except("required")
      raw = root_with({ "$ref" => "#/$defs/a+b" }).merge("$defs" => { "a b" => lax })

      expect(refusal_of(raw)).to include("#/$defs/a b doesn't list a, n in `required`")
    end

    it "leaves a $ref with a malformed escape to the validator" do
      raw = root_with({ "$ref" => "#/$defs/a%zz" }).merge("$defs" => {})

      expect { build(raw) }.to raise_error(Squishling::ConfigurationError)
    end

    it "ends on a schema that refers back to itself, reporting each object once" do
      raw = strict_object.except("additionalProperties").merge("$defs" => { "again" => { "$ref" => "#" } })
      raw["properties"] = { "a" => { "type" => "string" }, "n" => { "$ref" => "#/$defs/node" } }
      raw["$defs"]["node"] = raw.slice("type", "properties", "required")

      expect(refusal_of(raw).scan("must set `additionalProperties: false`").size).to eq(2)
    end

    it "tells the developer what to write, and never echoes a value of the schema" do
      properties = { "a" => { "const" => "hunter2" }, "n" => { "enum" => %w[swordfish] } }
      raw = strict_object.except("required").merge("properties" => properties)
      message = refusal_of(raw)

      expect(message).to include("list all of them in `required` and set `additionalProperties: false`",
        "nullable field")
      expect(message).not_to include("hunter2", "swordfish")
    end

    it "refuses with the same error from Squishling.verify, before any request" do
      klass = squishling_class do
        squishling model: "claude-haiku-4-5", purpose: "Triage."
        output_schema "type" => "object", "properties" => { "a" => { "type" => "string" } }
      end

      expect(Squishling.verify(klass).problems.map(&:message))
        .to contain_exactly(a_string_matching(/isn.t strict: # doesn.t list a in `required`; # must set/))
    end

    it "refuses a squished call before it makes a request" do
      klass = squishling_class do
        squishling model: "claude-haiku-4-5", purpose: "Triage."
        output_schema "type" => "object", "properties" => { "a" => { "type" => "string" } }
      end
      adapter = Squishling.config.adapter
      expect(adapter).not_to receive(:complete)

      expect { klass.call }.to raise_error(Squishling::ConfigurationError, /isn't strict/)
    end
  end

  describe "a schema that is strict" do
    it "builds a raw schema that lists every property and closes the object" do
      schema = build(strict_object)

      expect(schema.validate({ "a" => "x", "n" => 1 })).to be_empty
      expect(schema.validate({})).not_to be_empty
      expect(schema.validate({ "a" => "x", "n" => 1, "extra" => true })).not_to be_empty
      expect(schema.validate({ "a" => "x", "n" => nil })).not_to be_empty
    end

    it "builds nullable optional fields that are required but may be null, in either raw spelling" do
      raw = strict_object.merge(
        "properties" => { "a" => { "type" => %w[string null] },
                          "n" => { "anyOf" => [{ "type" => "integer" }, { "type" => "null" }] } }
      )
      schema = build(raw)

      expect(schema.validate({ "a" => nil, "n" => nil })).to be_empty
      expect(schema.validate({ "a" => nil })).not_to be_empty
      expect(schema.build({ "a" => nil, "n" => 2 }, squished: true).to_h).to eq(a: nil, n: 2)
    end

    it "builds strict objects at every level: nested, items, $defs, a union, and a $ref" do
      raw = root_with({ "type" => "array", "items" => { "$ref" => "#/$defs/thing" } }).merge(
        "$defs" => { "thing" => strict_object.merge("properties" => strict_object["properties"].merge(
          "inner" => { "anyOf" => [strict_object, { "type" => "null" }] }
        ), "required" => %w[a n inner]) },
        "definitions" => { "unused" => strict_object }
      )

      expect { build(raw) }.not_to raise_error
    end

    it "accepts an object with no properties: a free-form map and a bare object aren't typed results" do
      raw = root_with({ "type" => "object", "additionalProperties" => { "type" => "string" } })
      bare = root_with({ "type" => "object" })

      expect { build(raw) }.not_to raise_error
      expect { build(bare) }.not_to raise_error
    end

    it "accepts an empty object that is closed" do
      expect { build({ "type" => "object", "properties" => {}, "required" => [], "additionalProperties" => false }) }
        .not_to raise_error
    end

    it "ignores literal data that happens to look like a schema" do
      raw = strict_object.merge("properties" => {
        "a" => { "type" => "object", "const" => { "properties" => { "x" => 1 } },
                 "enum" => [{ "properties" => {} }], "default" => { "properties" => {} } },
        "n" => { "type" => "integer" }
      })

      expect { build(raw) }.not_to raise_error
    end

    it "doesn't check the conditional keywords, which are enforced locally and never sent to the provider" do
      raw = strict_object.merge(
        "if" => { "properties" => { "a" => { "const" => "x" } } },
        "then" => { "properties" => { "n" => { "minimum" => 1 } }, "required" => ["n"] }
      )

      expect { build(raw) }.not_to raise_error
    end

    it "builds a recursive schema that is strict" do
      again = { "anyOf" => [{ "$ref" => "#/$defs/node" }, { "type" => "null" }] }
      node = { "type" => "object", "properties" => { "next" => again }, "required" => ["next"],
               "additionalProperties" => false }

      expect { build(node.merge("$defs" => { "node" => node.except("$defs") })) }.not_to raise_error
    end

    it "builds what the DSL emits: nested objects, arrays of objects, optional fields, conditionals" do
      dsl = Schematist::Schema.create do
        string :status, enum: %w[approved rejected]
        optional(:reason) { string }
        given(status: "rejected") { string :reason, min_length: 1 }
        array :lines do
          object do
            string :sku
            optional(:note) { string }
          end
        end
        optional :address do
          object do
            string :city
            optional(:geo) { object { number :lat } }
          end
        end
      end

      expect { build(dsl) }.not_to raise_error
    end

    it "builds the judge's verdict schema" do
      expect { build(Squishling::Judge::VERDICT_SCHEMA) }.not_to raise_error
    end
  end
end
