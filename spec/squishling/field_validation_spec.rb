# frozen_string_literal: true

RSpec.describe Squishling::FieldValidation do
  let(:pattern_rule) do
    Class.new do
      def description = "At most 10 characters, one line."

      def call(value, **)
        errors = []
        errors << "must be at most 10 characters" if value.length > 10
        errors << "must be a single line" if value.include?("\n")
        errors
      end
    end.new
  end

  let(:klass) do
    rule = pattern_rule
    Class.new do
      include Squishling

      squishling escalation: %w[small large]
      purpose "Propose a regex."
      output_schema do
        optional(:pattern, description: "Regex source, or null.", validate: rule) { string }
        string :file, validate: lambda { |value, files:, **|
          "must be one of the offered files" unless files.include?(value)
        }
        string :note
      end
    end
  end

  let(:good) { { "pattern" => "a+", "file" => "a.rb", "note" => "ok" } }
  let(:inputs) { { files: %w[a.rb b.rb] } }

  it "re-asks with every failing field's message, prefixed with the field name" do
    chats = stub_llm({ "pattern" => "x" * 11, "file" => "z.rb", "note" => "n" }, good)

    expect(klass.call(**inputs).file).to eq("a.rb")
    expect(chats.last.messages.first).to include(
      "pattern: must be at most 10 characters", "file: must be one of the offered files"
    )
  end

  it "reports the failures as :validator details, field rules before squish_validate" do
    klass.squish_validate { |_result, **| "the note is wrong" }
    stub_llm({ "pattern" => "x" * 11, "file" => "a.rb", "note" => "n" },
      { "pattern" => "x" * 11, "file" => "a.rb", "note" => "n" })

    expect { klass.call(**inputs) }.to raise_error(Squishling::InvalidOutputError) do |error|
      expect(error.error_details.map(&:source).uniq).to eq([:validator])
      expect(error.errors).to eq(["pattern: must be at most 10 characters", "the note is wrong"])
    end
  end

  it "skips the rule of a null optional field" do
    stub_llm({ "pattern" => nil, "file" => "a.rb", "note" => "n" })

    expect(klass.call(**inputs).pattern).to be_nil
  end

  it "appends the rule's description to the field's, and keeps Ruby objects out of the schemas" do
    schema = klass.squishling_definition(:call).schema
    sent = schema.llm_schema["schema"]["properties"]["pattern"]

    expect(sent["description"]).to eq("Regex source, or null. At most 10 characters, one line.")
    expect(JSON.generate(schema.json_schema)).not_to include("Proc", "#<")
    expect(schema.json_schema["properties"]["file"].keys).to eq(["type"])
  end

  it "uses a rule's description alone when the field has none" do
    rule = pattern_rule
    schema = Class.new do
      include Squishling

      output_schema { string :x, validate: rule }
    end.output_schema

    expect(Squishling::Schema.for(schema).json_schema["properties"]["x"]["description"]).to eq(rule.description)
  end

  it "runs a Proc rule against the instance and a callable object directly" do
    seen = nil
    klass.class_eval { define_method(:marker) { :instance } }
    klass.output_schema do
      string :file, validate: proc { |value, **|
        seen = [marker, value]
        nil
      }
    end
    stub_llm({ "file" => "a.rb" })

    klass.call(**inputs)
    expect(seen).to eq([:instance, "a.rb"])
  end

  {
    "false" => [false, ["file: rejected by its validate: rule"]],
    "a String" => ["bad", ["file: bad"]],
    "an Array" => [%w[one two], ["file: one", "file: two"]]
  }.each do |label, (value, errors)|
    it "treats #{label} as a rejection" do
      klass.output_schema { string :file, validate: ->(_value, **) { value } }
      stub_llm({ "file" => "a" }, { "file" => "a" })

      expect { klass.call(**inputs) }.to raise_error(Squishling::InvalidOutputError) { |e| expect(e.errors).to eq(errors) }
    end
  end

  [nil, true, "", []].each do |value|
    it "accepts #{value.inspect}" do
      klass.output_schema { string :file, validate: ->(_value, **) { value } }
      stub_llm({ "file" => "a" })

      expect(klass.call(**inputs).file).to eq("a")
    end
  end

  it "refuses a return it can't read" do
    klass.output_schema { string :file, validate: ->(_value, **) { 5 } }
    stub_llm({ "file" => "a" })

    expect { klass.call(**inputs) }.to raise_error(Squishling::ConfigurationError, /validate: rule of file must return/)
  end

  it "doesn't run on the Ruby implementation's return" do
    klass.class_eval do
      squish_when { |ruby: false, **| !ruby }
      def call(**) = { pattern: "x" * 20, file: "nope", note: "n" }
    end
    stub_llm(nil)

    expect(klass.call(files: [], ruby: true).file).to eq("nope")
  end

  it "doesn't run on a judge's verdict" do
    output_check = Squishling::OutputCheck.new(klass.squishling_definition(:call), klass.new, files: [])
    prompt = Struct.new(:schema, :role).new(klass.squishling_definition(:call).schema, :judge)

    _result, errors = output_check.call(JSON.generate("pattern" => "x" * 20, "file" => "z", "note" => "n"), prompt)

    expect(errors).to be_empty
  end

  it "works in a squish block" do
    klass.squish(:other) do
      string :name, validate: ->(value, **) { "must be short" if value.length > 3 }
    end
    stub_llm({ "name" => "toolong" }, { "name" => "ok" })

    expect(klass.new.other.name).to eq("ok")
  end

  it "works on a prebuilt schema class that opts in" do
    schema = Class.new(Schematist::Schema) do
      extend Squishling::FieldValidation

      string :name, validate: ->(value, **) { "must be short" if value.length > 3 }
    end
    prebuilt = Class.new do
      include Squishling

      squishling escalation: %w[small large]
      purpose "Name it."
      output_schema schema
    end
    stub_llm({ "name" => "toolong" }, { "name" => "ok" })

    expect(prebuilt.call.name).to eq("ok")
  end

  it "lets an exception from a rule propagate" do
    klass.output_schema { string :file, validate: ->(_value, **) { raise KeyError, "boom" } }
    stub_llm({ "file" => "a" })

    expect { klass.call(**inputs) }.to raise_error(KeyError, "boom")
  end

  it "takes a String field name and a Method as the rule" do
    checker = Class.new { def check(value, **) = ("too long" if value.length > 1) }.new
    rule = checker.method(:check)
    klass.output_schema { string "file", validate: rule }
    stub_llm({ "file" => "ab" }, { "file" => "ab" })

    expect { klass.call(**inputs) }.to raise_error(Squishling::InvalidOutputError, /file: too long/)
  end

  it "caps the rule messages like other errors" do
    klass.output_schema { string :file, validate: ->(_value, **) { Array.new(25) { |i| "problem #{i}" } } }
    stub_llm({ "file" => "a" }, { "file" => "a" })

    expect { klass.call(**inputs) }.to raise_error(Squishling::InvalidOutputError) do |error|
      expect(error.errors.size).to eq(21)
      expect(error.error_details.last.source).to eq(:squishling)
    end
  end

  it "reads the rules of a schema given as an instance" do
    schema = Class.new(Schematist::Schema) do
      extend Squishling::FieldValidation

      string :name, validate: ->(_value, **) { "bad" }
    end

    expect(Squishling::Schema.new(schema.new).field_validators.keys).to eq([:name])
  end

  describe "declaration" do
    it "refuses validate: on a nested field" do
      expect do
        Class.new do
          include Squishling

          output_schema { object(:outer) { string :inner, validate: ->(_v, **) {} } }
        end
      end.to raise_error(Squishling::ConfigurationError, /top-level/)
    end

    it "refuses validate: on array items and any_of branches" do
      expect do
        Class.new do
          include Squishling

          output_schema { array(:xs) { string validate: ->(_v, **) {} } }
        end
      end.to raise_error(Squishling::ConfigurationError, /top-level/)
    end

    it "refuses an unnamed field" do
      expect do
        Class.new do
          include Squishling

          output_schema { string validate: ->(_v, **) {} }
        end
      end.to raise_error(Squishling::ConfigurationError, /needs a field name/)
    end

    it "refuses a rule that isn't callable" do
      expect do
        Class.new do
          include Squishling

          output_schema { string :x, validate: "nope" }
        end
      end.to raise_error(Squishling::ConfigurationError, /must respond to call/)
    end

    it "doesn't swallow other ArgumentErrors" do
      expect do
        Class.new do
          include Squishling

          output_schema { string :x, bogus: 1 }
        end
      end.to raise_error(ArgumentError, /bogus/)
    end
  end

  describe "Squishling.verify" do
    it "reports a rule that requires an input the method lacks" do
      klass.output_schema { string :file, validate: ->(_value, missing:, **) { missing } }
      klass.class_eval { def call(files:) = files }
      problems = Squishling.verify(klass).problems.map(&:message)

      expect(problems).to include(a_string_matching(/validate: rule of file requires missing:/))
    end

    it "reports a lambda that can't take the method's other inputs" do
      klass.output_schema { string :file, validate: ->(_value, files:) { files } }
      klass.class_eval { def call(files:, extra: nil) = [files, extra] }

      expect(Squishling.verify(klass).problems.map(&:message))
        .to include(a_string_matching(/validate: rule of file doesn't accept extra:/))
    end

    it "reports a lambda rule with no slot for the value" do
      klass.output_schema { string :file, validate: ->(files:, **) { files } }
      klass.class_eval { def call(files:) = files }

      expect(Squishling.verify(klass).problems.map(&:message))
        .to include(a_string_matching(/validate: rule of file doesn't take the field's value/))
    end

    it "reports a lambda rule that forgot **, which raises ArgumentError on a real call, not just at verify" do
      klass.output_schema { string :file, validate: ->(value) { value.length < 5 ? nil : "too long" } }
      klass.class_eval { def call(files:) = files }

      expect(Squishling.verify(klass).problems.map(&:message))
        .to include(a_string_matching(/validate: rule of file doesn't accept the method's inputs as keywords/))
    end

    it "passes a rule with no keyword parameter of its own, when the method's inputs fill its second positional" do
      klass.output_schema { string :file, validate: ->(value, inputs) { "bad" unless inputs[:files] == value } }
      klass.class_eval { def call(files:) = files }

      expect(Squishling.verify(klass)).to be_ok
    end

    it "passes a sound rule" do
      expect(Squishling.verify(klass)).to be_ok
    end
  end

  it "doesn't hold its rules in the cached Schema, which would keep the schema class from being collected" do
    rule = ->(value, **) { "bad" unless value == "x" }
    schema_class = described_class.create { string :a, validate: rule }
    schema = Squishling::Schema.for(schema_class)

    held = schema.instance_variables.map { |name| schema.instance_variable_get(name) }

    expect(held.none? { |value| value.equal?(rule) }).to be(true) # not include(rule): Proc#=== would call it
    expect(schema.field_validators).to eq(a: rule)
  end

  describe "when the schema class is collected between the liveness check and the read" do
    # The race, without GC: the reference still says it is alive, then the class is gone by the time it is read.
    def collected_after_alive_check(source)
      reference = source.instance_variable_get(:@ref)
      allow(reference).to receive(:weakref_alive?).and_return(true)
      allow(reference).to receive(:squishling_field_validators).and_raise(WeakRef::RefError, "Invalid Reference")
    end

    it "reads as no rules instead of raising" do
      schema = Squishling::Schema.new(described_class.create { string :a, validate: ->(_v, **) { "bad" } })
      collected_after_alive_check(schema.instance_variable_get(:@validators_source))

      expect(schema.field_validators).to eq({})
    end

    it "reads a collected override as no override rules, and keeps the schema's rules for other fields" do
      own = ->(_v, **) { "bad" }
      schema = Squishling::Schema.new(described_class.create do
        string :a, validate: own
        string :b, validate: own
      end)
      override = described_class.create { string :a, validate: ->(_v, **) { "worse" } }
      changed = schema.with_overrides(override, "Triage#call")
      collected_after_alive_check(changed.instance_variable_get(:@override_source))

      expect(changed.field_validators).to eq(b: own)
    end
  end
end
