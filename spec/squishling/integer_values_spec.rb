# frozen_string_literal: true

# JSON Schema accepts an integral float (3.0, 1e3) as an integer, so validation passes it and, unconverted, the typed
# result would hold a Float where the schema says `integer`.
RSpec.describe Squishling::IntegerValues do
  # A squished class over the properties; its Ruby method returns what ruby gives, else it defers to the LLM.
  def klass_for(properties, defs: nil, ruby: nil)
    schema = { "type" => "object", "properties" => properties, "required" => properties.keys,
               "additionalProperties" => false }
    schema["$defs"] = defs if defs
    Class.new do
      include Squishling

      purpose "x"
      output_schema(schema)

      define_method(:call) { |text: nil| ruby ? ruby.call : raise(NotImplementedError, text.to_s) }
    end
  end

  def llm(klass, reply)
    stub_llm(reply)
    klass.call(text: "x")
  end

  let(:integer) { { "type" => "integer" } }

  describe "an LLM reply" do
    it "types an integral Float as an Integer, whatever its spelling" do
      klass = klass_for({ "n" => integer, "m" => integer, "k" => integer })

      result = llm(klass, { "n" => 3.0, "m" => -0.0, "k" => 1e3 })

      expect(result.to_h).to eq(n: 3, m: 0, k: 1000)
      expect(result.to_h.values).to all(be_an(Integer))
      expect(result.n).to be_an(Integer)
      expect(JSON.generate(result.to_h)).to eq('{"n":3,"m":0,"k":1000}')
    end

    it "types integer fields in a symbol-keyed reply without changing the reply" do
      klass = klass_for({ "n" => integer, "ratio" => { "type" => "number" } })
      reply = { n: 3.0, ratio: 3.0 }.freeze

      result = llm(klass, reply)

      expect(result.n).to be(3)
      expect(result.ratio).to be_a(Float)
      expect(reply.fetch(:n)).to be_a(Float)
    end

    it "types a symbol-keyed reply through a $ref target" do
      row = { "type" => "object", "properties" => { "id" => integer }, "required" => ["id"],
              "additionalProperties" => false }
      props = { "n" => { "$ref" => "#/$defs/count" }, "row" => { "$ref" => "#/$defs/row" } }
      klass = klass_for(props, defs: { "count" => integer, "row" => row })

      result = llm(klass, { n: 2.0, row: { id: 3.0 } })

      expect(result.to_h).to eq(n: 2, row: { id: 3 })
      expect([result.n, result.row.id]).to all(be_an(Integer))
    end

    it "types a symbol-keyed reply through a union and a nullable branch" do
      row = { "type" => "object", "properties" => { "id" => integer }, "required" => ["id"],
              "additionalProperties" => false }
      klass = klass_for({ "item" => { "anyOf" => [{ "type" => "string" }, row] },
                          "maybe" => { "anyOf" => [row, { "type" => "null" }] } })

      result = llm(klass, { item: { id: 4.0 }, maybe: { id: 5.0 } })

      expect(result.to_h).to eq(item: { id: 4 }, maybe: { id: 5 })
      expect([result.item[:id], result.maybe[:id]]).to all(be_an(Integer))
      expect(llm(klass, { item: "a", maybe: nil }).to_h).to eq(item: "a", maybe: nil)
    end

    it "rejects a reply that spells one key as both a String and a Symbol, in either order" do
      klass = klass_for({ "n" => integer })

      [{ "n" => 3.0, n: 4.0 }, { n: 4.0, "n" => 3.0 }].each do |reply|
        stub_llm(reply)

        expect { klass.call(text: "x") }
          .to raise_error(Squishling::InvalidOutputError, /value JSON can't represent/)
      end
    end

    it "parses a JSON string reply the same way" do
      klass = klass_for({ "n" => integer })
      stub_llm('{"n": 3.0}')

      expect(klass.call(text: "x").n).to be(3)
    end

    it "makes a huge integral Float an Integer" do
      expect(llm(klass_for({ "n" => integer }), { "n" => 1e30 }).n).to eql(1e30.to_i)
    end

    it "rejects a non-integral Float" do
      klass = klass_for({ "n" => integer })
      stub_llm({ "n" => 3.5 })

      expect { klass.call(text: "x") }.to raise_error(Squishling::InvalidOutputError, /integer/)
    end

    it "rejects NaN and Infinity" do
      klass = klass_for({ "n" => integer })
      stub_llm({ "n" => Float::NAN })
      expect { klass.call(text: "x") }.to raise_error(Squishling::InvalidOutputError)

      stub_llm({ "n" => Float::INFINITY })
      expect { klass.call(text: "x") }.to raise_error(Squishling::InvalidOutputError)
    end

    it "types a nullable integer, and leaves null" do
      klass = klass_for({ "n" => { "type" => %w[integer null] },
                          "m" => { "anyOf" => [integer, { "type" => "null" }] } })

      typed = llm(klass, { "n" => 4.0, "m" => 5.0 })
      expect(typed.to_h).to eq(n: 4, m: 5)
      expect([typed.n, typed.m]).to all(be_an(Integer))
      expect(llm(klass, { "n" => nil, "m" => nil }).to_h).to eq(n: nil, m: nil)
    end

    it "types integers in an array" do
      klass = klass_for({ "ns" => { "type" => "array", "items" => integer } })

      result = llm(klass, { "ns" => [1.0, 2, 3e0] })

      expect(result.ns).to eq([1, 2, 3])
      expect(result.ns).to all(be_an(Integer))
    end

    it "types integers in nested objects, and objects in arrays" do
      row = { "type" => "object", "properties" => { "id" => integer }, "required" => ["id"],
              "additionalProperties" => false }
      klass = klass_for({ "inner" => row, "rows" => { "type" => "array", "items" => row } })

      result = llm(klass, { "inner" => { "id" => 7.0 }, "rows" => [{ "id" => 8.0 }, { "id" => 9 }, { id: 10.0 }] })

      expect(result.inner.id).to be_an(Integer)
      expect(result.rows.map(&:id)).to eq([8, 9, 10])
      expect(result.rows.map { |r| r.id.class }).to all(eq(Integer))
      expect(result.to_h).to eq(inner: { id: 7 }, rows: [{ id: 8 }, { id: 9 }, { id: 10 }])
    end

    it "types integers behind a $ref" do
      klass = klass_for({ "n" => { "$ref" => "#/$defs/count" } }, defs: { "count" => integer })

      expect(llm(klass, { "n" => 2.0 }).n).to be_an(Integer)
    end

    it "types a value taken by the integer branch of a union" do
      klass = klass_for({ "v" => { "anyOf" => [{ "type" => "string" }, integer] },
                        "w" => { "oneOf" => [{ "type" => "boolean" }, integer] } })

      result = llm(klass, { "v" => 6.0, "w" => 7.0 })

      expect(result.to_h).to eq(v: 6, w: 7)
      expect(result.v).to be_an(Integer)
      expect(result.w).to be_an(Integer)
    end

    it "types an object inside a union of several objects by the branch that accepts it" do
      with_id = { "type" => "object", "properties" => { "id" => integer }, "required" => ["id"],
                  "additionalProperties" => false }
      with_name = { "type" => "object", "properties" => { "name" => { "type" => "string" } },
                    "required" => ["name"], "additionalProperties" => false }
      klass = klass_for({ "item" => { "anyOf" => [with_name, with_id] } })

      expect(llm(klass, { "item" => { "id" => 3.0 } }).item[:id]).to be(3)
    end

    it "leaves a number field a Float, and an Integer there an Integer" do
      klass = klass_for({ "x" => { "type" => "number" }, "y" => { "type" => "number" } })

      result = llm(klass, { "x" => 3.0, "y" => 4 })

      expect(result.x).to be_a(Float).and eq(3.0)
      expect(result.y).to be(4)
    end

    it "leaves a Float that a number branch also accepts" do
      klass = klass_for({ "v" => { "anyOf" => [{ "type" => "number" }, integer] } })

      expect(llm(klass, { "v" => 3.0 }).v).to be_a(Float).and eq(3.0)
    end

    it "types a bare integer root" do
      klass = Class.new do
        include Squishling

        squish(:count, purpose: "x") { integer }

        def count(text) = raise(NotImplementedError, text)
      end
      stub_llm(5.0)

      expect(klass.new.count("x")).to be(5)
    end
  end

  describe "a hardened return" do
    let(:properties) do
      { "n" => integer, "m" => { "type" => %w[integer null] }, "ns" => { "type" => "array", "items" => integer } }
    end

    it "types an integral Float as an Integer, so both paths return the same type" do
      ruby = klass_for(properties, ruby: -> { { n: 3.0, m: 2.0, ns: [1.0, 2.0] } }).call
      from_llm = llm(klass_for(properties), { "n" => 3.0, "m" => 2.0, "ns" => [1.0, 2.0] })

      expect(ruby.squished?).to be(false)
      expect(ruby.to_h).to eq(n: 3, m: 2, ns: [1, 2])
      expect([ruby.n, ruby.m, *ruby.ns]).to all(be_an(Integer))
      expect(ruby.to_h).to eq(from_llm.to_h)
    end

    it "rejects a non-integral Float" do
      klass = klass_for({ "n" => integer }, ruby: -> { { n: 3.5 } })

      expect { klass.call }.to raise_error(Squishling::InvalidOutputError, /Deterministic/)
    end

    it "types a squish_fallback return" do
      klass = klass_for({ "n" => integer })
      klass.squish_fallback { |_error, **| { n: 8.0 } }
      stub_llm(Squishling::LLMError.new("down"))

      expect(klass.call(text: "x").n).to be(8)
    end

    it "leaves a number field a Float" do
      klass = klass_for({ "x" => { "type" => "number" } }, ruby: -> { { x: 3.0 } })

      expect(klass.call.x).to be_a(Float).and eq(3.0)
    end
  end
end
