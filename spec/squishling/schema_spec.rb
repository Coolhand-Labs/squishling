# frozen_string_literal: true

require "timeout"
require_relative "../support/strict_schema"

RSpec.describe Squishling::Schema do
  include StrictSchema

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

      expect { described_class.new(strict(raw)) }.not_to raise_error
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
    # These specs are about typing and $ref resolution, so their compact schemas are made strict first (StrictSchema).
    def compile(schema) = described_class.new(strict(schema))

    def build(schema, data)
      compile(schema).build(data, squished: true)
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

    def rows_schema(*prefix)
      rows = { "type" => %w[array null], "prefixItems" => prefix, "items" => { "$ref" => "#/$defs/row" } }
      row = { "type" => "object", "properties" => { "id" => { "type" => "integer" } } }
      strict("type" => "object", "properties" => { "rows" => rows }, "$defs" => { "row" => row })
    end

    it "types the prefix separately from the remaining rows on both paths" do
      raw = rows_schema(address)
      schema = described_class.new(raw)
      data = { "rows" => [{ "city" => "Oslo" }, { "id" => 7 }] }
      expect(schema.validate(data)).to be_empty
      expect(schema.validate({ "rows" => [{ "id" => 7 }] })).not_to be_empty

      operation = Class.new do
        include Squishling

        squishling model: "test-model"
        purpose "List the rows."
        output_schema raw
        squish_when { |remote:, **| remote }

        def call(rows:, **) = { rows: }
      end
      stub_llm(data)

      [false, true].each do |remote|
        result = operation.call(rows: data["rows"], remote:)
        expect(result.to_h).to eq(rows: [{ city: "Oslo" }, { id: 7 }])
        expect(result.rows.first).to have_attributes(city: "Oslo", squished?: remote)
        expect(result.rows.last).to have_attributes(id: 7, squished?: remote)
      end
    end

    it "types the first positions of a DSL tuple apart from its of: rows" do
      row = Class.new(Schematist::Schema) { integer :id }
      klass = squishling_class do
        squishling model: "test-model"
        purpose "List the rows."
        output_schema { tuple(:rows, of: row) { object { string :city } } }
        def call = { rows: [{ city: "Oslo" }, { id: 7 }] }
      end

      expect(klass.new.call.to_h).to eq(rows: [{ city: "Oslo" }, { id: 7 }])
    end

    it "types the objects of a DSL tuple without of: on both paths" do
      operation = squishling_class do
        squishling model: "test-model"
        purpose "Locate the trip."
        output_schema do
          tuple(:trip) do
            object { string :city }
            string
            object { integer :id }
          end
        end
        squish_when { |remote:, **| remote }
        def call(**) = { trip: [{ city: "Oslo" }, "via", { id: 7 }] }
      end
      stub_llm({ "trip" => [{ "city" => "Oslo" }, "via", { "id" => 7 }] })

      [false, true].each do |remote|
        result = operation.new.call(remote:)
        expect(result.trip.first).to have_attributes(city: "Oslo", squished?: remote)
        expect(result.trip.first[:city]).to eq("Oslo")
        expect(result.trip[1]).to eq("via")
        expect(result.trip.last).to have_attributes(id: 7, squished?: remote)
        expect(result.to_h).to eq(trip: [{ city: "Oslo" }, "via", { id: 7 }])
      end
    end

    it "types the prefix of a raw tuple with items: false, or with no items at all" do
      [{ "items" => false }, {}].each do |closed|
        rows = { "type" => %w[array null], "prefixItems" => [address, true] }.merge(closed)
        schema = described_class.new(strict("type" => "object", "properties" => { "rows" => rows }))
        data = { "rows" => [{ "city" => "Oslo" }, { "note" => "x" }] }
        result = schema.build(data, squished: true)

        expect(result.rows.first).to have_attributes(city: "Oslo", squished?: true)
        expect(result.to_h).to eq(rows: [{ city: "Oslo" }, { note: "x" }])
        expect(schema.build({ "rows" => [{ "city" => "Oslo" }] }, squished: true).rows.first.city).to eq("Oslo")
        expect(schema.build({ "rows" => [] }, squished: true).rows).to eq([])
        expect(schema.build({ "rows" => nil }, squished: true).rows).to be_nil
      end
    end

    it "does not fail on a position past the prefix of a closed tuple" do
      rows = { "type" => "array", "prefixItems" => [address], "items" => false }
      schema = described_class.new(strict("type" => "object", "properties" => { "rows" => rows }))
      data = { "rows" => [{ "city" => "Oslo" }, { "city" => "Rome" }, 3] }

      expect(schema.validate(data)).not_to be_empty
      expect(schema.build(data, squished: true).to_h).to eq(rows: [{ city: "Oslo" }, { city: "Rome" }, 3])
    end

    it "types the first positions of a closed tuple that leads back to itself" do
      itself = { "$ref" => "#/$defs/pair" }
      pair = { "type" => "array", "prefixItems" => [address, { "anyOf" => [itself, { "type" => "null" }] }] }
      schema = { "type" => "object", "properties" => { "pair" => itself }, "$defs" => { "pair" => pair } }
      data = { "pair" => [{ "city" => "Oslo" }, [{ "city" => "Rome" }, nil]] }

      expect(build(schema, data).to_h).to eq(pair: [{ city: "Oslo" }, [{ city: "Rome" }, nil]])
    end

    it "holds the objects of a tuple without of: to the reserved names and to type: object" do
      tuple = lambda do |name, type|
        header = { "properties" => { name => { "type" => "string" } } }
        header["type"] = type if type
        { "type" => "object", "properties" => { "rows" => { "type" => "array", "prefixItems" => [header] } } }
      end

      expect { compile(tuple.call("city", "object")) }.not_to raise_error
      expect { compile(tuple.call("class", "object")) }
        .to raise_error(Squishling::ConfigurationError, /clash with methods the result needs: class/)
      expect { compile(tuple.call("city", nil)) }
        .to raise_error(Squishling::ConfigurationError, /`properties` whose `type` isn't "object"/)
    end

    it "reports a bad object in a tuple without of: through Squishling.verify" do
      operation = squishling_class do
        squishling model: "test-model"
        purpose "Locate the trip."
        output_schema do
          tuple(:trip) { object { string :class } }
        end
        def call = { trip: [{ class: "x" }] }
      end

      expect(Squishling.verify(operation).problems.map(&:message)).to include(/clash with methods the result needs/)
    end

    it "types the first positions of a tuple whose rest is a scalar, and holds them to the reserved names" do
      tuple = lambda do |name|
        header = { "type" => "object", "properties" => { name => { "type" => "string" } } }
        rows = { "type" => "array", "prefixItems" => [header], "items" => { "type" => "string" } }
        { "type" => "object", "properties" => { "rows" => rows } }
      end
      rows = build(tuple.call("city"), { "rows" => [{ "city" => "Oslo" }, "a"] }).rows

      expect(rows.first.city).to eq("Oslo")
      expect(rows.last).to eq("a")
      expect { compile(tuple.call("class")) }
        .to raise_error(Squishling::ConfigurationError, /clash with methods the result needs: class/)
    end

    it "types an array that leads back to itself through its first positions and its items" do
      itself = { "$ref" => "#/$defs/tree" }
      tree = { "type" => "array", "prefixItems" => [address, itself], "items" => itself }
      schema = { "type" => "object", "properties" => { "tree" => itself }, "$defs" => { "tree" => tree } }
      data = { "tree" => [{ "city" => "Oslo" }, [{ "city" => "Rome" }], [{ "city" => "Lima" }]] }

      expect(build(schema, data).to_h).to eq(tree: [{ city: "Oslo" }, [{ city: "Rome" }], [{ city: "Lima" }]])
    end

    it "keeps each prefix position, including a boolean schema, even for a short array" do
      schema = described_class.new(rows_schema(true, address))
      rows = [{ "note" => "start" }, { "city" => "Oslo" }, { "id" => 7 }]

      expect(schema.build({ "rows" => rows }, squished: true).to_h)
        .to eq(rows: [{ note: "start" }, { city: "Oslo" }, { id: 7 }])
      expect(schema.build({ "rows" => rows.take(1) }, squished: true).to_h).to eq(rows: [{ note: "start" }])
      expect(schema.build({ "rows" => [] }, squished: true).rows).to eq([])
      expect(schema.build({ "rows" => nil }, squished: true).rows).to be_nil
    end

    it "uses items throughout when an older draft only reaches prefixItems through a reference" do
      schema = rows_schema(true, address).merge("$schema" => "https://json-schema.org/draft/2019-09/schema")
      schema["properties"]["home"] = { "$ref" => "#/properties/rows/prefixItems/1" }
      schema["required"] << "home"
      data = { "home" => { "city" => "Oslo" }, "rows" => [{ "id" => 7 }, { "id" => 8 }] }

      result = described_class.new(schema).build(data, squished: true)
      expect(result.rows.map(&:id)).to eq([7, 8])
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

      expect { compile(schema) }.to raise_error(Squishling::ConfigurationError, /properties.*type/)
    end

    it "uses the first referenced schema with its own result fields" do
      alias_schema = {
        "$ref" => "#/$defs/address", "type" => "object", "properties" => { "label" => { "type" => "string" } }
      }
      schema = { "$ref" => "#/$defs/alias", "$defs" => { "alias" => alias_schema, "address" => address } }
      # Each strict schema forbids the other's keys, so no output satisfies both; the result is typed, not validated.
      data = { "city" => "Oslo", "label" => "home" }

      expect(build(schema, data).to_h).to eq(label: "home")
    end

    # What a chain is typed as when a $ref has fields of its own next to it. These already had a type, so they keep it.
    it "keeps the fields that a reference with fields of its own next to it was typed with" do
      own = { "$ref" => "#/$defs/address", "type" => "object", "properties" => { "label" => { "type" => "string" } } }
      defs = { "alias" => { "$ref" => "#/$defs/own" }, "own" => own,
               "address" => address.except("additionalProperties") }
      schema = {
        "type" => "object", "$defs" => defs,
        "properties" => { "near" => { "$ref" => "#/$defs/own" }, "far" => { "$ref" => "#/$defs/alias" } }
      }
      data = { "city" => "Oslo", "label" => "home" }

      expect(build(schema,
        { "near" => data, "far" => data }).to_h).to eq(near: { city: "Oslo" }, far: { label: "home" })
    end

    it "leaves untyped a direct reference to fields next to a reference that types nothing" do
      own = { "$ref" => "#/$defs/base", "type" => "object", "properties" => { "label" => { "type" => "string" } } }
      schema = {
        "type" => "object",
        "properties" => { "near" => { "$ref" => "#/$defs/own" }, "far" => { "$ref" => "#/$defs/alias" } },
        "$defs" => { "alias" => { "$ref" => "#/$defs/own" }, "own" => own, "base" => { "type" => "object" } }
      }
      result = build(schema, { "near" => { "label" => "x" }, "far" => { "label" => "x" } })

      expect(result.near).to eq({ label: "x" })
      expect(result.far).to have_attributes(label: "x")
    end

    it "types the target of a reference refined by keywords that don't type anything" do
      refinements = {
        "either" => { "anyOf" => [{ "required" => ["city"] }, { "required" => ["zip"] }] },
        "one" => { "oneOf" => [{ "required" => ["city"] }, { "required" => ["zip"] }] },
        "single" => { "anyOf" => [{ "required" => ["city"] }] },
        "fields" => { "properties" => { "city" => { "minLength" => 2 } } },
        "items" => { "items" => { "type" => "null" } }
      }
      schema = {
        "type" => "object", "properties" => refinements.to_h { |name, _| [name, { "$ref" => "#/$defs/#{name}" }] },
        "$defs" => refinements.transform_values { |refined| refined.merge("$ref" => "#/$defs/address") }
          .merge("address" => address)
      }
      result = build(schema, refinements.transform_values { { "city" => "Oslo" } })

      expect(refinements.keys.map { |name| result[name] }).to all(have_attributes(city: "Oslo"))
    end

    it "types the root, and a property, through a longer chain of refined references" do
      refined = lambda { |name|
        { "$ref" => "#/$defs/#{name}", "anyOf" => [{ "required" => ["city"] }, { "minProperties" => 1 }] }
      }
      defs = { "a" => refined.call("b"), "b" => refined.call("c"), "c" => refined.call("address"),
               "address" => address }
      to_a = { "$ref" => "#/$defs/a" }
      data = { "city" => "Oslo" }

      expect(build(to_a.merge("$defs" => defs), data)).to have_attributes(city: "Oslo")
      nested = { "type" => "object", "properties" => { "home" => to_a }, "$defs" => defs }
      expect(build(nested, { "home" => data }).home).to have_attributes(city: "Oslo")
    end

    it "types an array through several references" do
      schema = {
        "type" => "object", "properties" => { "homes" => { "$ref" => "#/$defs/a" } },
        "$defs" => { "a" => { "$ref" => "#/$defs/b" }, "b" => { "$ref" => "#/$defs/list" },
                     "list" => { "type" => "array", "items" => address } }
      }

      expect(build(schema,
        { "homes" => [{ "city" => "Oslo" }] }).homes).to contain_exactly(have_attributes(city: "Oslo"))
    end

    it "leaves a reference to the root, or to an anchor, untyped" do
      schema = {
        "type" => "object", "$defs" => { "a" => address.merge("$anchor" => "place") },
        "properties" => { "next" => { "$ref" => "#" }, "home" => { "$ref" => "#place" } }
      }

      expect(build(schema, { "next" => { "home" => nil }, "home" => { "city" => "Oslo" } }).to_h)
        .to eq(next: { home: nil }, home: { city: "Oslo" })
    end

    it "compiles a long chain of unions that lead back to its start, even in a Fiber's small stack" do
      levels = (0...60).to_h do |level|
        operation = { "type" => "object", "properties" => { "left" => { "$ref" => "#/$defs/level0" } } }
        ["level#{level}", { "anyOf" => [operation, { "$ref" => "#/$defs/level#{level + 1}" }] }]
      end
      schema = { "type" => "object", "properties" => { "value" => { "$ref" => "#/$defs/level0" } },
                 "$defs" => levels.merge("level60" => address) }

      expect(Fiber.new { compile(schema) }.resume.result_class.members).to eq([:value])
    end

    it "types a referenced schema by its own items, or its own nullable union, before the reference next to it" do
      item = { "type" => "object", "properties" => { "label" => { "type" => "string" } } }
      to_address = { "$ref" => "#/$defs/address" }
      to_places = { "$ref" => "#/$defs/places" }
      schema = {
        "type" => "object", "properties" => %w[list any one].to_h { |name| [name, { "$ref" => "#/$defs/#{name}" }] },
        "$defs" => {
          "list" => to_places.merge("items" => item),
          "any" => to_address.merge("anyOf" => [item, { "type" => "null" }]),
          "one" => to_address.merge("oneOf" => [item, { "type" => "null" }]),
          "places" => { "type" => "array" }, "address" => address.except("additionalProperties")
        }
      }
      data = { "city" => "Oslo", "label" => "home" }

      expect(build(schema, { "list" => [data], "any" => data, "one" => data }).to_h)
        .to eq(list: [{ label: "home" }], any: { label: "home" }, one: { label: "home" })
    end

    it "types a schema with one class however the references to it are spelled" do
      schema = {
        "type" => "object",
        "properties" => { "site" => { "$ref" => "#/components/site" },
                          "home" => { "$ref" => "#/components/site/properties/home" } },
        "components" => { "site" => { "type" => "object", "properties" => { "home" => address } } }
      }
      result = build(schema, { "site" => { "home" => { "city" => "Oslo" } }, "home" => { "city" => "Oslo" } })

      expect(result.home).to eq(result.site.home)
    end

    it "refuses a schema that is applied to the same value over and over, however it gets back to itself" do
      itself = { "$ref" => "#/$defs/a" }
      [
        { "allOf" => [itself] }, { "anyOf" => [address, itself] }, { "oneOf" => [itself, { "type" => "null" }] },
        { "not" => itself }, { "if" => itself }, itself, address.merge(itself)
      ].each do |endless|
        schema = {
          "type" => "object", "$defs" => { "a" => endless },
          "properties" => { "list" => { "type" => "array", "items" => { "$ref" => "#/$defs/a" } } }
        }

        expect { compile(schema) }
          .to raise_error(Squishling::ConfigurationError, %r{leads back to itself at #/\$defs/a})
      end
    end

    it "accepts recursion that ends: through properties or items, behind a condition, or in an unused definition" do
      itself = { "$ref" => "#/$defs/a" }
      properties = { "city" => { "type" => "string" }, "next" => { "anyOf" => [itself, { "type" => "null" }] } }
      node = address.merge("properties" => properties, "required" => %w[city next])
      [
        node, { "type" => "array", "items" => itself }, { "type" => "array", "prefixItems" => [itself] },
        { "if" => { "type" => "array", "minItems" => 9 }, "then" => itself },
        { "if" => { "type" => "object" }, "else" => itself }, { "dependentSchemas" => { "x" => itself } }
      ].each do |finite|
        compiled = compile("type" => "object", "properties" => { "value" => itself },
          "$defs" => { "a" => finite, "unused" => { "$ref" => "#/$defs/unused" } },
          "definitions" => { "unused" => { "$ref" => "#/definitions/unused" } })

        expect(compiled.validate({ "value" => finite["type"] == "array" ? [] : { "city" => "Oslo", "next" => nil } }))
          .to be_empty
      end
    end

    it "accepts a definition that one value is checked against twice" do
      home = { "$ref" => "#/$defs/address" }
      schema = {
        "type" => "object", "$defs" => { "address" => address },
        "properties" => { "home" => { "anyOf" => [home, { "allOf" => [home] }] } }
      }

      expect(compile(schema).validate({ "home" => { "city" => "Oslo" } })).to be_empty
    end

    it "accepts a definition that contains itself below a union" do
      near = { "anyOf" => [{ "$ref" => "#/$defs/place" }, { "type" => "null" }] }
      place = { "type" => "object", "properties" => { "near" => near } }
      schema = {
        "type" => "object", "properties" => { "home" => near },
        "$defs" => { "place" => { "anyOf" => [place, { "type" => "null" }] } }
      }

      expect(compile(schema).validate({ "home" => { "near" => { "near" => nil } } })).to be_empty
    end

    it "leaves values of a boolean schema, and the items of a tuple, untyped" do
      schema = {
        "$schema" => "https://json-schema.org/draft/2019-09/schema", "type" => "object", "$defs" => { "any" => true },
        "properties" => { "any" => true, "same" => { "$ref" => "#/$defs/any" }, "pair" => { "items" => [address] },
                          "maybe" => { "anyOf" => [true, { "type" => "null" }] } }
      }
      data = { "any" => { "a" => 1 }, "same" => [1], "maybe" => 1, "pair" => [{ "city" => "Oslo" }] }

      expect(build(schema, data).to_h).to eq(any: { a: 1 }, same: [1], pair: [{ city: "Oslo" }], maybe: 1)
    end

    it "types embedded resources that declare the same $id apart" do
      site = ->(name) { { "$id" => "same", "type" => "object", "properties" => { name => { "type" => "string" } } } }
      schema = { "type" => "object", "properties" => { "a" => site.call("x"), "b" => site.call("y") } }

      expect(build(schema, { "a" => { "x" => "1" }, "b" => { "y" => "2" } }).to_h).to eq(a: { x: "1" }, b: { y: "2" })
    end

    it "types equal schemas apart when their references lead to different definitions" do
      part = { "type" => "object", "properties" => { "item" => { "$ref" => "#/$defs/item" } } }
      resource = lambda do |id, name|
        item = { "type" => "object", "properties" => { name => { "type" => "string" } } }
        { "$id" => id, "type" => "object", "properties" => { "part" => part }, "$defs" => { "item" => item } }
      end
      schema = { "type" => "object",
                 "properties" => { "a" => resource.call("a", "x"), "b" => resource.call("b", "y") } }
      data = { "a" => { "part" => { "item" => { "x" => "1" } } }, "b" => { "part" => { "item" => { "y" => "2" } } } }

      expect(build(schema, data).to_h).to eq(a: { part: { item: { x: "1" } } }, b: { part: { item: { y: "2" } } })
    end

    it "refuses a refinement without a type that a longer chain leads to, as it does one a single reference leads to" do
      refinement = { "$ref" => "#/$defs/address", "properties" => { "city" => { "minLength" => 2 } } }
      defs = { "a" => { "$ref" => "#/$defs/b" }, "b" => { "$ref" => "#/$defs/refined" }, "refined" => refinement,
               "address" => address }

      %w[refined b a].each do |name|
        expect { compile("$ref" => "#/$defs/#{name}", "$defs" => defs) }
          .to raise_error(Squishling::ConfigurationError, /properties.*type/)
      end
    end

    # Drafts 4, 6 and 7 ignore whatever stands next to a $ref, so nothing validates those fields.
    it "types by the reference alone where the draft ignores what stands next to it" do
      own = { "$ref" => "#/definitions/address", "type" => "object", "properties" => { "label" => {} } }
      schema = { "$schema" => "http://json-schema.org/draft-07/schema#", "$ref" => "#/definitions/own",
                 "definitions" => { "own" => own, "address" => address } }

      expect(build(schema, { "city" => "Oslo" })).to have_attributes(city: "Oslo")
    end

    it "keeps the first type along the chain: a class before the null of a contradictory alias" do
      defs = { "null" => { "type" => "null" }, "place" => address.merge("$ref" => "#/$defs/null"),
               "alias" => { "$ref" => "#/$defs/place" } }
      schema = {
        "type" => "object", "$defs" => defs,
        "properties" => { "home" => { "anyOf" => [{ "$ref" => "#/$defs/alias" }, { "type" => "null" }] } }
      }

      expect(build(schema, { "home" => { "city" => "Oslo" } }).home).to have_attributes(city: "Oslo")
    end

    it "types an array by its own items before an object that a longer chain of references leads to" do
      list = { "$ref" => "#/$defs/alias", "items" => { "type" => "object", "properties" => { "label" => {} } } }
      schema = {
        "type" => "object", "properties" => { "list" => { "$ref" => "#/$defs/list" } },
        "$defs" => { "list" => list, "alias" => { "$ref" => "#/$defs/address" }, "address" => address }
      }

      expect(build(schema, { "list" => [{ "label" => "home" }] }).list).to all(have_attributes(label: "home"))
    end

    it "compiles a one-branch union that leads back to itself below a discriminator" do
      pet = { "type" => "object", "discriminator" => { "propertyName" => "kind" }, "required" => ["kind"],
              "anyOf" => [{ "$ref" => "#/components/schemas/Alias" }],
              "oneOf" => [{ "$ref" => "#/components/schemas/Cat" }, { "$ref" => "#/components/schemas/Dog" }] }
      schema = {
        "$schema" => "https://spec.openapis.org/oas/3.1/dialect/base", "type" => "object",
        "properties" => { "pet" => { "$ref" => "#/components/schemas/Pet" } },
        "components" => { "schemas" => { "Pet" => pet, "Alias" => { "$ref" => "#/components/schemas/Pet" },
                                         "Cat" => { "type" => "object" }, "Dog" => { "type" => "object" } } }
      }

      expect(compile(schema).validate({ "pet" => { "kind" => "Dog" } })).to be_empty
    end

    it "types a property the same whichever property is declared first, even in a union that leads back to itself" do
      to = ->(name) { { "$ref" => "#/components/schemas/#{name}" } }
      union = ->(*names) { { "discriminator" => { "propertyName" => "kind" }, "oneOf" => names.map(&to) } }
      schemas = {
        "C" => union.call("Z", "B").merge("anyOf" => [to.call("D")]), "D" => union.call("B"),
        "B" => union.call("C").merge(to.call("E")), "Z" => { "type" => "object" },
        "E" => { "type" => "object", "properties" => { "kind" => {} } }
      }

      [%w[C], %w[C D], %w[D C]].each do |names|
        schema = {
          "$schema" => "https://spec.openapis.org/oas/3.1/dialect/base", "type" => "object",
          "properties" => names.to_h { |name| [name, to.call(name)] }, "components" => { "schemas" => schemas }
        }

        expect(build(schema, { "C" => { "kind" => "Z" } })["C"]).to have_attributes(kind: "Z")
      end
    end

    it "compiles a ladder of unions next to references to the same schema without walking it twice" do
      ladder = (0...40).to_h do |step|
        to_next = { "$ref" => "#/$defs/step#{step + 1}" }
        ["step#{step}", to_next.merge("anyOf" => [to_next])]
      end
      schema = { "type" => "object", "properties" => { "value" => { "$ref" => "#/$defs/step0" } },
                 "$defs" => ladder.merge("step40" => { "type" => "string" }) }

      expect(Timeout.timeout(10) { compile(schema) }.result_class.members).to eq([:value])
    end

    it "treats a value whose items are refused as any other untyped value" do
      schema = { "type" => "object", "properties" => { "pair" => { "prefixItems" => [address], "items" => false } } }

      expect(build(schema, { "pair" => { "a" => 1 } }).pair).to eq(a: 1)
    end

    it "symbolizes a Hash the same under any array schema that has typed positions" do
      closed = { "prefixItems" => [address], "items" => false }
      [closed, { "prefixItems" => [address] }, { "items" => address }].each do |keywords|
        schema = { "type" => "object", "properties" => { "pair" => keywords } }

        expect(build(schema, { "pair" => { "a" => 1 } }).pair).to eq(a: 1)
      end
    end

    it "reports a malformed properties in Squishling.verify, by its path" do
      operation = Class.new do
        include Squishling

        squishling model: "test-model"
        purpose "Name the city."
        output_schema "type" => "object", "properties" => { "city" => { "type" => "object", "properties" => [] } },
          "required" => ["city"], "additionalProperties" => false
        def call(city:) = { city: }
      end

      messages = Squishling.verify(operation).problems.map(&:message)

      expect(messages).to contain_exactly(%r{#/properties/city/properties must be an object})
    end

    it "accepts a union that a discriminator in an OpenAPI dialect picks the branch of" do
      pet = { "type" => "object", "discriminator" => { "propertyName" => "kind" }, "required" => ["kind"],
              "oneOf" => [{ "$ref" => "#/components/schemas/Pet" }, { "$ref" => "#/components/schemas/Cat" }] }
      schema = {
        "type" => "object", "properties" => { "pet" => { "$ref" => "#/components/schemas/Pet" } },
        "components" => { "schemas" => { "Pet" => pet, "Cat" => { "type" => "object" } } }
      }
      dialect = { "$schema" => "https://spec.openapis.org/oas/3.1/dialect/base" }

      expect(compile(schema.merge(dialect)).validate({ "pet" => { "kind" => "Cat" } })).to be_empty
      expect { compile(schema) }.to raise_error(Squishling::ConfigurationError, /leads back to itself/)
    end

    it "reports a reference cycle through Squishling.verify" do
      operation = Class.new do
        include Squishling

        squishling model: "test-model"
        purpose "Name the city."
        def call(city:) = { city: }
      end
      operation.output_schema(strict("type" => "object", "properties" => {
        "city" => { "anyOf" => [{ "$ref" => "#/properties/city" }, { "type" => "null" }] }
      }))

      expect(Squishling.verify(operation).problems.map(&:message)).to include(/leads back to itself/)
    end

    it "follows an alias to the null branch of a nullable oneOf" do
      schema = {
        "type" => "object",
        "properties" => { "home" => { "oneOf" => [{ "$ref" => "#/$defs/none" }, { "$ref" => "#/$defs/address" }] } },
        "$defs" => { "none" => { "$ref" => "#/$defs/null" }, "null" => { "type" => "null" }, "address" => address }
      }

      expect(build(schema, { "home" => { "city" => "Oslo" } }).home).to have_attributes(city: "Oslo")
      expect(build(schema, { "home" => nil }).home).to be_nil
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
      compiled = compile(schema)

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
      compiled = compile(schema)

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
      compiled = compile(schema)

      expect(compiled.validate(data)).to be_empty
      expect(compiled.build(data, squished: false).tree).to eq(data.fetch("tree"))
    end

    it "refuses a nullable reference cycle, which no output could be validated against" do
      a = { "$ref" => "#/$defs/a" }
      b = { "$ref" => "#/$defs/b" }
      null = { "type" => "null" }
      schema = {
        "type" => "object", "properties" => { "value" => a },
        "$defs" => { "a" => { "anyOf" => [b, null] }, "b" => { "anyOf" => [a, null] } }
      }

      expect { compile(schema) }.to raise_error(Squishling::ConfigurationError, /leads back to itself/)
    end

    it "refuses an alias cycle, which no output could be validated against" do
      a = { "$ref" => "#/$defs/a" }
      b = { "$ref" => "#/$defs/b" }
      schema = a.merge("$defs" => { "a" => b, "b" => a })

      expect { compile(schema) }.to raise_error(Squishling::ConfigurationError, /leads back to itself/)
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
      validation = compile(schema)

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
