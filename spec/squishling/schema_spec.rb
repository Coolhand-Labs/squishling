# frozen_string_literal: true

RSpec.describe Squishling::Schema do
  let(:json_schema) do
    {
      "type" => "object",
      "properties" => { "label" => { "type" => "string" } },
      "required" => ["label"],
      "additionalProperties" => false
    }
  end

  describe "#validate" do
    it "keeps the schema's own text whole, however long, and cuts only the pointer a hostile key makes" do
      values = Array.new(60) { |n| "allowed_value_number_#{n}" }
      schema = described_class.new("type" => "object", "additionalProperties" => false, "required" => ["pick"],
        "properties" => { "pick" => { "type" => "string", "enum" => values } })

      errors = schema.validate({ "pick" => "nope", "bad`key\n#{'k' * 300}" => 1 })

      enum_error = errors.find { |message| message.include?("allowed_value_number_59") }
      expect(enum_error.length).to be > 1_000
      expect(enum_error).to include(*values)
      key_error = errors.find { |message| message.include?("disallowed additional property") }
      expect(key_error).to match(%r{\Aobject property at `/bad`key k+…` is a disallowed additional property\z})
      expect(key_error.length).to be < 200
    end

    # A root without any object type is refused when the schema is built; a union that includes "object" still
    # lets a non-object through validation, so #validate catches it.
    it "rejects a non-object when a raw Hash schema's type is a union that includes object" do
      schema = described_class.new(json_schema.merge("type" => %w[object string array]))

      expect(schema.validate("hello")).to eq(["root must be an object"])
      expect(schema.validate([1, 2])).to eq(["root must be an object"])
      expect(schema.validate({ "label" => "ok" })).to be_empty
    end
  end

  describe "eager $ref resolution" do
    def with_ref(ref, defs: { "tag" => { "type" => "string" } })
      { "type" => "object", "properties" => { "label" => { "$ref" => ref } }, "required" => ["label"],
        "additionalProperties" => false, "$defs" => defs }
    end

    it "keeps working for a reference to a local $defs entry" do
      schema = described_class.new(with_ref("#/$defs/tag"))

      expect(schema.validate({ "label" => "ok" })).to be_empty
      expect(schema.validate({ "label" => 1 })).not_to be_empty
    end

    it "resolves a $ref inside $defs and a recursive definition" do
      defs = { "tag" => { "type" => "string" },
               "node" => { "type" => "object", "properties" => { "next" => { "$ref" => "#/$defs/node" } } } }
      raw = with_ref("#/$defs/tag", defs:).merge("allOf" => [{ "$ref" => "#/$defs/node" }])

      expect { described_class.new(raw) }.not_to raise_error
    end

    it "raises a ConfigurationError for a remote $ref at build, without fetching it" do
      expect { described_class.new(with_ref("https://example.com/schemas/tag.json")) }
        .to raise_error(Squishling::ConfigurationError, %r{\$ref that can.t be resolved.*schemas/tag\.json})
    end

    it "raises a ConfigurationError for a $ref to a $defs entry that doesn't exist" do
      expect { described_class.new(with_ref("#/$defs/missing")) }
        .to raise_error(Squishling::ConfigurationError, /\$ref that can't be resolved/)
    end

    it "finds an unresolvable $ref in a subschema kept under a keyword json_schemer doesn't know" do
      unknown = { "tag" => { "properties" => { "b" => { "$ref" => "#/nope" } } } }
      raw = with_ref("#/x-defs/tag").merge("x-defs" => unknown)

      expect { described_class.new(raw) }.to raise_error(Squishling::ConfigurationError, /can't be resolved/)
    end

    it "raises a ConfigurationError for a malformed $ref or a remote $schema" do
      expect { described_class.new(with_ref("not a uri")) }.to raise_error(Squishling::ConfigurationError)
      expect { described_class.new(json_schema.merge("$schema" => "https://example.com/meta")) }
        .to raise_error(Squishling::ConfigurationError)
    end

    it "reports the unresolvable $ref before a missing type: object, and each error on its own" do
      untyped = with_ref("#/$defs/tag").except("type")

      expect { described_class.new(untyped.merge("properties" => { "a" => { "$ref" => "http://example.com/x" } })) }
        .to raise_error(Squishling::ConfigurationError, /can't be resolved/)
      expect { described_class.new(untyped) }
        .to raise_error(Squishling::ConfigurationError, /type: "object"/)
    end

    it "finds an unresolvable $ref nested in a subschema" do
      raw = { "type" => "object", "additionalProperties" => false, "required" => ["list"],
              "properties" => { "list" => { "type" => "array", "items" => { "$ref" => "http://example.com/x" } } } }

      expect { described_class.new(raw) }.to raise_error(Squishling::ConfigurationError)
    end
  end

  describe ".for" do
    it "returns the same Schema for the same raw schema, and for a copy of it" do
      expect(described_class.for(json_schema)).to equal(described_class.for(json_schema))
      expect(described_class.for(json_schema)).to equal(described_class.for(Marshal.load(Marshal.dump(json_schema))))
    end

    it "holds raw schemas weakly, so a reloaded schema class can be collected" do
      expect(described_class::CACHE).to be_a(ObjectSpace::WeakKeyMap)
    end

    it "does not cache a schema that failed to build" do
      bad = { "type" => "object", "properties" => { "a" => { "$ref" => "http://example.com/x" } } }

      2.times { expect { described_class.for(bad) }.to raise_error(Squishling::ConfigurationError) }
    end
  end

  describe "accepted output_schema forms" do
    it "accepts any object that responds to to_json_schema" do
      duck = Struct.new(:schema) { def to_json_schema = schema }.new(json_schema)
      schema = described_class.new(duck)

      expect(schema.json_schema).to eq(json_schema)
      expect(schema.validate({ "label" => "ok" })).to be_empty
      expect(schema.validate({ "label" => 1 })).not_to be_empty
      expect(schema.build({ "label" => "ok" }, squished: true).label).to eq("ok")
    end

    it "sends a duck-typed schema to the provider as a strict schema" do
      duck = Struct.new(:schema) { def to_json_schema = schema }.new(json_schema)

      expect(described_class.new(duck).llm_schema).to include("schema" => json_schema, "strict" => true)
    end

    it "enforces strict mode on a duck-typed schema that sets strict: false" do
      duck = Struct.new(:schema) { def to_json_schema = schema }.new(json_schema.merge("strict" => false))

      expect { described_class.new(duck) }.to raise_error(Squishling::ConfigurationError, /strict/)
    end

    it "rejects a value that is neither a Hash, a Schematist schema, nor responds to to_json_schema" do
      ["a string", 42, nil, Object.new, [json_schema]].each do |raw|
        expect { described_class.new(raw) }
          .to raise_error(Squishling::ConfigurationError, /Unsupported output_schema: #{Regexp.escape(raw.inspect)}/)
      end
    end

    it "rejects a class that is not a Schematist::Schema" do
      expect { described_class.new(String) }
        .to raise_error(Squishling::ConfigurationError, /String is not a Schematist::Schema/)
    end

    it "surfaces an unsupported schema when a squished method runs, before any request is made" do
      klass = Class.new do
        include Squishling

        purpose "Classify."
        output_schema Object.new
      end
      chats = stub_llm({ "label" => "ok" })

      expect { klass.call(text: "x") }.to raise_error(Squishling::ConfigurationError, /Unsupported output_schema/)
      expect(chats).to be_empty
    end
  end

  describe "$ref resolution when typing results" do
    def build(schema, data)
      described_class.new(schema).build(data, squished: true)
    end

    let(:address) do
      {
        "type" => "object",
        "properties" => { "city" => { "type" => "string" } },
        "required" => ["city"],
        "additionalProperties" => false
      }
    end

    it "types a property that references a local definition" do
      schema = {
        "type" => "object",
        "properties" => { "home" => { "$ref" => "#/$defs/address" } },
        "required" => ["home"],
        "additionalProperties" => false,
        "$defs" => { "address" => address }
      }

      result = build(schema, { "home" => { "city" => "Oslo" } })

      expect(result.home).to be_a(Data)
      expect(result.home.city).to eq("Oslo")
      expect(result.home).to be_squished
      expect(result.to_h).to eq(home: { city: "Oslo" })
    end

    it "types arrays of referenced objects and optional references" do
      schema = {
        "type" => "object",
        "properties" => {
          "stops" => { "type" => "array", "items" => { "$ref" => "#/$defs/address" } },
          "billing" => { "anyOf" => [{ "$ref" => "#/$defs/address" }, { "type" => "null" }] }
        },
        "required" => %w[stops billing],
        "additionalProperties" => false,
        "$defs" => { "address" => address }
      }

      result = build(schema, { "stops" => [{ "city" => "Oslo" }, { "city" => "Bergen" }], "billing" => nil })

      expect(result.stops.map(&:city)).to eq(%w[Oslo Bergen])
      expect(result.billing).to be_nil
      expect(build(schema, { "stops" => [], "billing" => { "city" => "Rome" } }).billing.city).to eq("Rome")
    end

    it "resolves a ref through nested definition paths" do
      schema = {
        "type" => "object",
        "properties" => { "home" => { "$ref" => "#/definitions/geo/address" } },
        "required" => ["home"],
        "additionalProperties" => false,
        "definitions" => { "geo" => { "address" => address } }
      }

      expect(build(schema, { "home" => { "city" => "Oslo" } }).home.city).to eq("Oslo")
    end

    it "types the root through a chain of references" do
      schema = {
        "$ref" => "#/$defs/alias",
        "$defs" => { "alias" => { "$ref" => "#/$defs/address" }, "address" => address }
      }

      operation = Class.new do
        include Squishling

        squishling model: "test-model"
        purpose "Name the city."
        output_schema schema
        squish_when { |city:| city == "Bergen" }

        def call(city:) = { city: }
      end
      stub_llm({ "city" => "Bergen" })

      ruby_result = operation.call(city: "Oslo")
      llm_result = operation.call(city: "Bergen")
      expect(ruby_result).to have_attributes(city: "Oslo", squished?: false)
      expect(llm_result).to be_an_instance_of(ruby_result.class)
      expect(llm_result).to have_attributes(city: "Bergen", squished?: true)
    end

    it "types a nested result through several references" do
      schema = {
        "type" => "object", "properties" => { "home" => { "$ref" => "#/$defs/first" } },
        "$defs" => { "first" => { "$ref" => "#/$defs/second" },
                     "second" => { "$ref" => "#/$defs/address" }, "address" => address }
      }

      expect(build(schema, { "home" => { "city" => "Oslo" } }).home).to have_attributes(city: "Oslo")
    end

    it "requires an object type even when properties are reached through several references" do
      schema = {
        "$ref" => "#/$defs/alias",
        "$defs" => { "alias" => { "$ref" => "#/$defs/address" }, "address" => address.except("type") }
      }

      expect { described_class.new(schema) }.to raise_error(Squishling::ConfigurationError, /properties.*type/)
    end

    it "uses the first referenced schema with its own result fields" do
      alias_schema = {
        "$ref" => "#/$defs/address", "type" => "object", "properties" => { "label" => { "type" => "string" } }
      }
      schema = {
        "$ref" => "#/$defs/alias",
        "$defs" => { "alias" => alias_schema, "address" => address.except("additionalProperties") }
      }
      compiled = described_class.new(schema)
      data = { "city" => "Oslo", "label" => "home" }

      expect(compiled.validate(data)).to be_empty
      expect(compiled.build(data, squished: true).to_h).to eq(label: "home")
    end

    it "resolves escaped pointers within their embedded schema resource" do
      embedded = {
        "$id" => "location", "type" => "object", "properties" => { "home" => { "$ref" => "#/$defs/a~1b" } },
        "$defs" => { "a/b" => address }
      }
      schema = {
        "type" => "object", "properties" => { "site" => embedded },
        "$defs" => { "a/b" => { "type" => "object", "properties" => { "label" => { "type" => "string" } } } }
      }
      data = { "site" => { "home" => { "city" => "Oslo" } } }
      compiled = described_class.new(schema)

      expect(compiled.validate(data)).to be_empty
      expect(compiled.build(data, squished: true).site.home).to have_attributes(city: "Oslo")
    end

    it "decodes escaped path tokens when typing a referenced object" do
      schema = {
        "type" => "object", "properties" => { "home" => { "$ref" => "#/$defs/a~1b~01" } },
        "$defs" => { "a/b~1" => address }
      }

      expect(build(schema, { "home" => { "city" => "Oslo" } }).home).to have_attributes(city: "Oslo")
    end

    it "uses an indexed schema target that the validator resolved" do
      schema = {
        "type" => "object", "properties" => { "home" => { "$ref" => "#/$defs/optional/anyOf/0" } },
        "$defs" => { "optional" => { "anyOf" => [address, { "type" => "null" }] } }
      }

      expect(build(schema, { "home" => { "city" => "Oslo" } }).home).to have_attributes(city: "Oslo")
    end

    it "types objects reached through a recursive array and preserves nullable items" do
      rows = {
        "type" => "array",
        "items" => { "anyOf" => [{ "$ref" => "#/$defs/row" }, { "type" => "null" }] }
      }
      row = {
        "type" => "object",
        "properties" => { "children" => { "$ref" => "#/$defs/rows" } },
        "required" => ["children"], "additionalProperties" => false
      }
      schema = {
        "type" => "object", "properties" => { "rows" => { "$ref" => "#/$defs/rows" } },
        "required" => ["rows"], "additionalProperties" => false, "$defs" => { "rows" => rows, "row" => row }
      }
      data = { "rows" => [{ "children" => [{ "children" => [] }, nil] }] }
      compiled = described_class.new(schema)

      expect(compiled.validate(data)).to be_empty
      outer = compiled.build(data, squished: true).rows.first
      child, empty = outer.children
      expect(child).to be_an_instance_of(outer.class)
      expect(child).to have_attributes(children: [], squished?: true)
      expect(empty).to be_nil
    end

    it "compiles an array whose items reference the array itself" do
      tree_ref = { "$ref" => "#/$defs/tree" }
      schema = {
        "type" => "object", "properties" => { "tree" => tree_ref },
        "$defs" => { "tree" => { "type" => "array", "items" => tree_ref } }
      }
      data = { "tree" => [[[]], []] }
      compiled = described_class.new(schema)

      expect(compiled.validate(data)).to be_empty
      expect(compiled.build(data, squished: false).tree).to eq(data.fetch("tree"))
    end

    it "leaves a nullable reference cycle without a concrete result type untyped at build time" do
      a = { "$ref" => "#/$defs/a" }
      b = { "$ref" => "#/$defs/b" }
      null = { "type" => "null" }
      schema = {
        "type" => "object", "properties" => { "value" => a },
        "$defs" => { "a" => { "anyOf" => [b, null] }, "b" => { "anyOf" => [a, null] } }
      }

      expect(build(schema, { "value" => nil }).value).to be_nil
    end

    it "keeps an alias cycle without a concrete schema untyped at build time" do
      a = { "$ref" => "#/$defs/a" }
      b = { "$ref" => "#/$defs/b" }
      schema = a.merge("$defs" => { "a" => b, "b" => a })

      expect(described_class.new(schema).result_class).to be_nil
    end

    it "types a recursive schema to any depth with one shared class" do
      node = {
        "type" => "object",
        "properties" => {
          "name" => { "type" => "string" },
          "children" => { "type" => "array", "items" => { "$ref" => "#/$defs/node" } }
        },
        "required" => %w[name children],
        "additionalProperties" => false
      }
      schema = node.merge("$defs" => { "node" => node })
      data = { "name" => "a", "children" => [{ "name" => "b", "children" => [{ "name" => "c", "children" => [] }] }] }

      result = build(schema, data)

      expect(result.children.first.children.first.name).to eq("c")
      expect(result.children.first.class).to eq(result.children.first.children.first.class)
      expect(result.to_h).to eq(
        name: "a", children: [{ name: "b", children: [{ name: "c", children: [] }] }]
      )
    end

    it "fails at build for a non-local or dangling ref, rather than leaving values untyped" do
      %w[https://example.com/address.json #/$defs/nope].each do |ref|
        schema = {
          "type" => "object",
          "properties" => { "home" => { "$ref" => ref } },
          "required" => ["home"],
          "additionalProperties" => false
        }

        expect { build(schema, { "home" => { "city" => "Oslo" } }) }
          .to raise_error(Squishling::ConfigurationError, /\$ref that can't be resolved/)
      end
    end

    it "still validates referenced objects against the full schema" do
      schema = {
        "type" => "object",
        "properties" => { "home" => { "$ref" => "#/$defs/address" } },
        "required" => ["home"],
        "additionalProperties" => false,
        "$defs" => { "address" => address }
      }
      validation = described_class.new(schema)

      expect(validation.validate({ "home" => { "city" => "Oslo" } })).to be_empty
      expect(validation.validate({ "home" => { "city" => 7 } })).not_to be_empty
      expect(validation.validate({ "home" => {} })).not_to be_empty
    end
  end

  describe ".plain" do
    let(:schema) do
      described_class.new({ "type" => "object", "properties" => { "name" => { "type" => "string" } },
                            "required" => ["name"], "additionalProperties" => false })
    end

    it "returns a typed result as string-keyed JSON data" do
      expect(described_class.plain(schema.build({ "name" => "a" }, squished: true))).to eq("name" => "a")
    end

    it "returns bare JSON values as themselves" do
      expect(described_class.plain("yes")).to eq("yes")
      expect(described_class.plain(%w[foo bar])).to eq(%w[foo bar])
    end

    it "unwraps typed results held in an Array" do
      typed = schema.build({ "name" => "a" }, squished: false)

      expect(described_class.plain([typed])).to eq([{ "name" => "a" }])
    end
  end
end
