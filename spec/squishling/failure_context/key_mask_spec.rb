# frozen_string_literal: true

RSpec.describe Squishling::FailureContext::KeyMask do
  def mask(data, schema) = described_class.new(schema).call(data)

  let(:object) do
    lambda do |properties|
      { "type" => "object", "properties" => properties, "required" => properties.keys, "additionalProperties" => false }
    end
  end
  let(:string) { { "type" => "string" } }

  it "keeps declared keys and masks the rest, leaving values alone" do
    schema = object.call("a" => string)

    expect(mask({ "a" => "1", "123-45-6789" => "2" }, schema)).to eq("a" => "1", "[key]" => "2")
  end

  it "numbers several unknown keys in the order they come, and skips a name the schema declares" do
    schema = object.call("a" => string, "[key 2]" => string)

    masked = mask({ "x" => 1, "a" => 2, "y" => 3, "[key 2]" => 4, "z" => 5 }, schema)

    expect(masked).to eq("[key]" => 1, "a" => 2, "[key 3]" => 3, "[key 2]" => 4, "[key 4]" => 5)
    expect(masked.size).to eq(5)
  end

  it "numbers by position, so what a key was shows in neither its name nor its number" do
    schema = object.call("a" => string)

    expect(mask({ "p" => 1, "q" => 2 }, schema)).to eq("[key]" => 1, "[key 2]" => 2)
    expect(mask({ "q" => 1, "p" => 2 }, schema)).to eq("[key]" => 1, "[key 2]" => 2)
  end

  it "follows nested objects, and arrays of objects" do
    schema = object.call("inner" => object.call("a" => string),
      "list" => { "type" => "array", "items" => object.call("b" => string) })
    data = { "inner" => { "a" => 1, "s" => 2 }, "list" => [{ "b" => 1, "t" => 2 }, { "u" => 3 }] }

    expect(mask(data, schema)).to eq(
      "inner" => { "a" => 1, "[key]" => 2 }, "list" => [{ "b" => 1, "[key]" => 2 }, { "[key]" => 3 }]
    )
  end

  it "follows tuples by position" do
    schema = { "type" => "array", "prefixItems" => [object.call("a" => string), object.call("b" => string)] }

    expect(mask([{ "a" => 1, "x" => 1 }, { "b" => 1, "y" => 1 }], schema))
      .to eq([{ "a" => 1, "[key]" => 1 }, { "b" => 1, "[key]" => 1 }])
  end

  it "follows a $ref into $defs, and a reference to the whole schema" do
    schema = object.call("child" => { "$ref" => "#/$defs/node" }, "self" => { "$ref" => "#" }).merge(
      "$defs" => { "node" => object.call("name" => string) }
    )
    data = { "child" => { "name" => 1, "x" => 2 }, "self" => { "child" => { "y" => 1 }, "z" => 2 } }

    expect(mask(data, schema)).to eq(
      "child" => { "name" => 1, "[key]" => 2 }, "self" => { "child" => { "[key]" => 1 }, "[key]" => 2 }
    )
  end

  it "keeps a key any union branch declares" do
    schema = { "anyOf" => [object.call("a" => string), object.call("b" => object.call("c" => string))] }

    expect(mask({ "a" => 1, "b" => { "c" => 2, "d" => 3 }, "e" => 4 }, schema))
      .to eq("a" => 1, "b" => { "c" => 2, "[key]" => 3 }, "[key]" => 4)
  end

  it "masks every key where the schema says nothing: a free-form map, an unresolvable $ref, an empty schema" do
    free = { "type" => "object", "additionalProperties" => true }
    schema = object.call("map" => free, "out" => { "$ref" => "https://example.com/x" }, "any" => {}, "n" => true)
    data = { "map" => { "k" => { "deep" => 1 } }, "out" => { "k" => 1 }, "any" => { "k" => 1 }, "n" => { "k" => 1 } }

    expect(mask(data, schema)).to eq(
      "map" => { "[key]" => { "[key]" => 1 } }, "out" => { "[key]" => 1 }, "any" => { "[key]" => 1 },
      "n" => { "[key]" => 1 }
    )
  end

  it "follows the values of a map that says what they hold, with its own keys masked" do
    schema = { "type" => "object", "additionalProperties" => object.call("a" => string) }

    expect(mask({ "k" => { "a" => 1, "x" => 2 }, "j" => { "a" => 3 } }, schema))
      .to eq("[key]" => { "a" => 1, "[key]" => 2 }, "[key 2]" => { "a" => 3 })
  end

  it "stops at a schema that refers back to itself without reaching a property" do
    schema = { "$ref" => "#/$defs/loop", "$defs" => { "loop" => { "$ref" => "#/$defs/loop" } } }

    expect(mask({ "k" => 1 }, schema)).to eq("[key]" => 1)
  end

  it "returns scalars as they are" do
    expect(mask("text", string)).to eq("text")
    expect(mask([1, nil], { "type" => "array" })).to eq([1, nil])
  end

  it "keeps a key any allOf or oneOf branch declares, and a $ref into `definitions` or with escapes" do
    branch = { "oneOf" => [object.call("b" => { "$ref" => "#/definitions/a~1b" })] }
    schema = { "allOf" => [object.call("a" => string), branch],
               "definitions" => { "a/b" => object.call("c" => string) } }

    expect(mask({ "a" => 1, "b" => { "c" => 1, "x" => 2 }, "y" => 3 }, schema))
      .to eq("a" => 1, "b" => { "c" => 1, "[key]" => 2 }, "[key]" => 3)
  end

  it "fails closed at a reference it can't follow: a missing target, an anchor, a remote one" do
    refs = ["#/$defs/missing", "#anchor", "other.json#/x"]

    refs.each do |ref|
      expect(mask({ "k" => 1 }, { "$ref" => ref })).to eq("[key]" => 1)
    end
  end

  it "follows a reference cycle through properties" do
    schema = { "$ref" => "#/$defs/a", "$defs" => { "a" => object.call("next" => { "$ref" => "#/$defs/b" }),
                                                   "b" => object.call("next" => { "$ref" => "#/$defs/a" }) } }

    expect(mask({ "next" => { "next" => { "next" => { "x" => 1 } } } }, schema))
      .to eq("next" => { "next" => { "next" => { "[key]" => 1 } } })
  end

  it "keeps a declared key beside an undeclared one under additionalProperties: true" do
    schema = { "type" => "object", "properties" => { "a" => string }, "additionalProperties" => true }

    expect(mask({ "a" => 1, "b" => 2 }, schema)).to eq("a" => 1, "[key]" => 2)
  end

  it "reads `items` after `prefixItems` only for what follows it, and a draft 7 tuple's rest under additionalItems" do
    modern = { "prefixItems" => [object.call("a" => string)], "items" => object.call("b" => string) }
    draft7 = { "items" => [object.call("a" => string)], "additionalItems" => object.call("b" => string) }

    [modern, draft7].each do |schema|
      expect(mask([{ "a" => 1, "b" => 2 }, { "a" => 3, "b" => 4 }], schema))
        .to eq([{ "a" => 1, "[key]" => 2 }, { "[key]" => 3, "b" => 4 }])
    end
  end

  it "masks nothing in data that holds no Hash" do
    expect(mask([[1, "a"], nil], { "type" => "array" })).to eq([[1, "a"], nil])
  end

  describe "#message" do
    let(:schema) do
      object.call("m" => { "type" => "object", "additionalProperties" => { "type" => "integer" } },
        "n" => { "type" => "integer" })
    end
    let(:data) { { "m" => { "k/1" => "s", "j" => 2 }, "n" => 1 } }
    let(:masker) { described_class.new(schema).tap { |masker| masker.call(data) } }

    it "says where the value sits in the masked result, and keeps the rest of what the schema said" do
      expect(masker.message("value at `/m/k~11` is not an integer",
        "/m/k~11")).to eq("value at `/m/[key]` is not an integer")
      expect(masker.message("value at `/n` is not a string", "/n")).to eq("value at `/n` is not a string")
      expect(masker.message("value at root is not an array", "")).to eq("value at root is not an array")
    end

    it "says nothing of a pointer the mask doesn't know, or a message that doesn't quote it" do
      unreadable = described_class::UNREADABLE

      expect(masker.message("value at `/m/k~1…` is not an integer", "/m/k~1…")).to eq(unreadable)
      expect(masker.message("value is not an integer", "/m/k~11")).to eq(unreadable)
      expect(masker.message("value at /m/k~11 is not an integer", "/m/k~11")).to eq(unreadable)
    end
  end
end
