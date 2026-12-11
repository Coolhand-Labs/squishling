# frozen_string_literal: true

require "squishling/testing"

RSpec.describe Squishling::Schema::Patterns do
  include Squishling::Testing::RSpec

  let(:slug_schema) do
    {
      "type" => "object",
      "properties" => { "slug" => { "type" => "string", "pattern" => "^[a-z0-9-]+$" } },
      "required" => ["slug"],
      "additionalProperties" => false
    }
  end

  def schema_for(raw) = Squishling::Schema.new(raw)

  def with_property(property, extra = {})
    { "type" => "object", "properties" => { "v" => property }, "required" => ["v"], "additionalProperties" => false }
      .merge(extra)
  end

  describe "#validate" do
    let(:schema) { schema_for(slug_schema) }

    it "accepts a value the pattern matches as a whole" do
      expect(schema.validate({ "slug" => "ok-123" })).to be_empty
    end

    it "anchors ^ and $ to the whole string, not to each line" do
      ["ok\nrm -rf /", "rm -rf /\nok", "abc\n", "\nabc", "ok\r\nok", "ok ok"].each do |reply|
        expect(schema.validate({ "slug" => reply })).not_to be_empty, "expected #{reply.inspect} to be refused"
      end
    end

    it "keeps an unanchored pattern a search, as JSON Schema defines it" do
      schema = schema_for(with_property({ "type" => "string", "pattern" => "[0-9]+" }))

      expect(schema.validate({ "v" => "abc 42\nxyz" })).to be_empty
      expect(schema.validate({ "v" => "abc" })).not_to be_empty
    end

    it "uses the Unicode classes ECMA-262 allows" do
      schema = schema_for(with_property({ "type" => "string", "pattern" => "^\\p{L}+$" }))

      expect(schema.validate({ "v" => "Zoë" })).to be_empty
      expect(schema.validate({ "v" => "Zoë\n1" })).not_to be_empty
    end
  end

  describe "a typed call" do
    let(:klass) do
      raw = slug_schema
      Class.new do
        include Squishling

        squishling escalation: [{ model: "small", attempts: 2 }]
        purpose "Name the page."
        output_schema raw
      end
    end

    it "refuses a reply that smuggles a line after the match, and asks again" do
      fake = fake_squishling do |llm|
        llm.step(:any).reply({ "slug" => "ok\nrm -rf /" }, { "slug" => "ok-1" })
      end

      expect(klass.call(text: "x").slug).to eq("ok-1")
      expect(fake.requests.size).to eq(2)
    end

    it "refuses a reply with a trailing newline, and raises InvalidOutputError when no attempt passes" do
      fake_squishling { |llm| llm.step(:any).reply({ "slug" => "ok\n" }) }

      expect { klass.call(text: "x") }.to raise_error(Squishling::InvalidOutputError)
    end

    it "returns a valid reply as the typed result" do
      fake_squishling { |llm| llm.step(:any).reply({ "slug" => "ok-1" }) }

      expect(klass.call(text: "x").slug).to eq("ok-1")
    end

    it "checks a deterministic return the same way" do
      raw = slug_schema
      ruby = Class.new do
        include Squishling

        squishling model: "small"
        purpose "Name the page."
        output_schema raw

        def call(text:) = result(slug: "#{text}\nrm -rf /")
      end
      fake_squishling

      expect { ruby.call(text: "ok") }.to raise_error(Squishling::InvalidOutputError)
    end
  end

  describe "a pattern the schema can't use" do
    {
      "an inline flag" => "(?i)abc",
      "a POSIX bracket class" => "^[[:alpha:]]+$",
      "\\A and \\z" => "\\Aabc\\z",
      "\\h" => "^\\h+$",
      "an atomic group" => "(?>a+)b",
      "a possessive quantifier" => "a++",
      "an unbalanced group" => "(abc"
    }.each do |name, pattern|
      it "raises a ConfigurationError at build for #{name}, naming the pattern and where it is" do
        raw = with_property({ "type" => "string", "pattern" => pattern })

        expect { schema_for(raw) }.to raise_error(Squishling::ConfigurationError) { |error|
          expect(error.message).to include(pattern.inspect, "#/properties/v/pattern", "ECMA-262")
        }
      end
    end

    it "is found in a nested schema: $defs, a union, items, patternProperties, and a branch of allOf" do
      bad = { "type" => "string", "pattern" => "(?i)x" }
      nested = {
        "$defs" => with_property({ "$ref" => "#/$defs/s" }, "$defs" => { "s" => bad, "t" => { "type" => "string" } }),
        "anyOf" => with_property({ "anyOf" => [{ "type" => "null" }, bad] }),
        "oneOf" => with_property({ "oneOf" => [{ "type" => "null" }, bad] }),
        "allOf" => with_property({ "allOf" => [bad] }),
        "items" => with_property({ "type" => "array", "items" => bad }),
        "not" => with_property({ "not" => bad }),
        "if/then" => with_property({ "if" => { "type" => "string" }, "then" => bad }),
        "dependentSchemas" => with_property({}, "dependentSchemas" => { "v" => { "properties" => { "w" => bad } } }),
        "prefixItems" => with_property({ "type" => "array", "prefixItems" => [{ "type" => "null" }, bad] }),
        "contains" => with_property({ "type" => "array", "contains" => bad }),
        "propertyNames" => with_property({ "type" => "object", "propertyNames" => bad }),
        "dependencies" => with_property({}, "dependencies" => { "v" => bad })
      }

      nested.each do |where, raw|
        expect { schema_for(raw) }.to raise_error(Squishling::ConfigurationError, /\(\?i\)x/), "missed it in #{where}"
      end
    end

    it "reads a field named pattern in a dependency map as a name, not a keyword" do
      required = { "type" => "object", "properties" => { "pattern" => { "type" => "string" } },
                   "dependentRequired" => { "pattern" => ["flags"] }, "dependencies" => { "pattern" => ["flags"] } }
      schemas = { "dependentSchemas" => { "pattern" => { "required" => ["flags"] } } }

      expect { Squishling::Schema::Patterns.check!(required) }.not_to raise_error
      expect { Squishling::Schema::Patterns.check!(schemas) }.not_to raise_error
    end

    it "leaves metadata under an extension keyword or a $comment alone, even with a pattern key in it" do
      hints = { "pattern" => 5, "nested" => [{ "pattern" => nil }, { "pattern" => "(?i)x" }] }
      property = { "type" => "string", "x-ui" => hints, "$comment" => hints, "default" => hints }
      raw = with_property(property, "x-meta" => hints)

      expect { schema_for(raw) }.not_to raise_error
    end

    it "still refuses a pattern under an extension keyword that a $ref leads into" do
      slug = { "type" => "string", "pattern" => "\\h" }
      raw = with_property({ "$ref" => "#/x-defs/slug" }, "x-defs" => { "slug" => slug })

      expect { schema_for(raw) }
        .to raise_error(Squishling::ConfigurationError, /has a pattern that can't be used.*\\h.*ECMA-262/)
    end

    it "refuses a pattern in a default that a $ref leads into" do
      raw = with_property({ "$ref" => "#/properties/w/default" })
      raw["properties"]["w"] = { "default" => { "type" => "string", "pattern" => "\\h" } }

      expect { schema_for(raw) }.to raise_error(Squishling::ConfigurationError, /ECMA-262/)
    end

    it "raises a ConfigurationError for a pattern that isn't a String" do
      [5, nil, ["a"]].each do |pattern|
        expect { schema_for(with_property({ "type" => "string", "pattern" => pattern })) }
          .to raise_error(Squishling::ConfigurationError, %r{#/properties/v/pattern must be a String})
      end
    end

    it "checks a challenger's output_schema_override, which builds its own validator" do
      champion = Squishling::Schema.for(Squishling::FieldValidation.create { string :slug })
      strict = Squishling::FieldValidation.create { string :slug, pattern: "^[a-z]+$" }
      ruby_only = Squishling::FieldValidation.create { string :slug, pattern: "\\A[a-z]+\\z" }

      expect { champion.with_overrides(ruby_only, "Page#call") }
        .to raise_error(Squishling::ConfigurationError, /ECMA-262/)
      overridden = champion.with_overrides(strict, "Page#call")
      expect(overridden.validate({ "slug" => "abc" })).to be_empty
      expect(overridden.validate({ "slug" => "abc\n" })).not_to be_empty
    end

    it "checks a $defs entry nothing refers to" do
      unused = { "type" => "string", "pattern" => "(?i)x" }
      raw = with_property({ "type" => "string" }, "$defs" => { "unused" => unused })

      expect { schema_for(raw) }
        .to raise_error(Squishling::ConfigurationError, %r{#/\$defs/unused/pattern})
    end

    it "checks each key of patternProperties" do
      raw = { "type" => "object", "properties" => {}, "required" => [], "additionalProperties" => false,
              "patternProperties" => { "^ok$" => { "type" => "string" }, "(?i)b" => { "type" => "string" } } }

      expect { schema_for(raw) }
        .to raise_error(Squishling::ConfigurationError, %r{"\(\?i\)b".*#/patternProperties})
    end

    it "accepts a property named pattern, and a pattern-looking enum or default" do
      raw = {
        "type" => "object",
        "properties" => {
          "pattern" => { "type" => "string", "enum" => ["(?i)x"], "default" => "(?i)x" },
          "other" => { "type" => "string", "const" => "(?i)x", "examples" => ["(?i)x"] }
        },
        "required" => %w[pattern other], "additionalProperties" => false
      }

      expect { schema_for(raw) }.not_to raise_error
    end

    it "surfaces from a Schematist field's pattern: before any request is made" do
      klass = Class.new do
        include Squishling

        squishling model: "small"
        purpose "Name the page."
        output_schema { string :slug, pattern: "(?i)ab" }
      end
      fake = fake_squishling { |llm| llm.step(:any).reply({ "slug" => "ab" }) }

      expect { klass.call(text: "x") }.to raise_error(Squishling::ConfigurationError, /ECMA-262/)
      expect(fake.requests).to be_empty
    end

    it "fails Squishling.verify, never a call" do
      raw = with_property({ "anyOf" => [{ "type" => "null" }, { "type" => "string", "pattern" => "(?i)x" }] })
      klass = Class.new do
        include Squishling

        squishling model: "small"
        purpose "Name the page."
        output_schema raw
      end
      fake = fake_squishling

      report = Squishling.verify(klass)

      expect(report).not_to be_ok
      expect(report.problems.join).to include("ECMA-262", "#/properties/v/anyOf/1/pattern")
      expect(fake.requests).to be_empty
    end
  end

  describe "the schemas Schematist builds" do
    it "validates a pattern the DSL emits with whole-string anchors" do
      klass = Class.new do
        include Squishling

        squishling model: "small"
        purpose "Name the page."
        output_schema { string :slug, pattern: "^[a-z]+$" }
      end
      schema = Squishling::Schema.for(klass.output_schema)

      expect(schema.validate({ "slug" => "abc" })).to be_empty
      expect(schema.validate({ "slug" => "abc\n" })).not_to be_empty
    end
  end
end
