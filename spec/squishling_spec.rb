# frozen_string_literal: true

# The strict-payload checks below run RubyLLM's own schema normalizer on what the RubyLLM adapter is handed.
require "ruby_llm"

RSpec.describe Squishling do
  let(:invoice_parser) do
    Class.new do
      include Squishling

      purpose "Extract invoice fields."
      output_schema do
        string :invoice_number
        number :total
        array :line_items do
          object do
            string :description
            number :amount
          end
        end
      end
      squish_when { |client_name:, **| client_name != "acme" }

      def call(client_name:, data:)
        result(invoice_number: "ACME-#{data}", total: 10, line_items: [{ description: client_name, amount: 10 }])
      end
    end
  end

  let(:llm_invoice) do
    { "invoice_number" => "INV-42", "total" => 1250.0,
      "line_items" => [{ "description" => "Widgets", "amount" => 1250.0 }] }
  end

  describe "routing" do
    it "runs the deterministic path when the predicate is falsy" do
      chats = stub_llm

      result = invoice_parser.call(client_name: "acme", data: "7")

      expect(result.invoice_number).to eq("ACME-7")
      expect(result.squished?).to be(false)
      expect(chats).to be_empty
    end

    it "sends the inputs to the LLM when the predicate is truthy" do
      chats = stub_llm(llm_invoice)

      result = invoice_parser.call(client_name: "globex", data: "raw,csv")

      expect(result.squished?).to be(true)
      expect(result.total).to eq(1250.0)
      expect(JSON.parse(chats.first.messages.first))
        .to eq("arguments" => { "client_name" => "globex", "data" => "raw,csv" })
      expect(chats.first.instructions).to start_with("Extract invoice fields.")
    end

    it "falls back to the LLM when the method raises NotImplementedError" do
      klass = Class.new do
        include Squishling

        purpose "Summarize."
        output_schema { string :summary }

        def call(text) = raise(NotImplementedError)
      end
      chats = stub_llm({ "summary" => "short" })

      expect(klass.call("long text").summary).to eq("short")
      expect(JSON.parse(chats.first.messages.first)).to eq("arguments" => { "text" => "long text" })
    end

    it "falls back to the LLM when the stub is a define_method block or spans several lines" do
      klass = Class.new do
        include Squishling

        purpose "Summarize."
        output_schema { string :summary }
        squish :from_block, :multi_line

        define_method(:from_block) { |text| raise NotImplementedError, text }

        def multi_line(text)
          raise NotImplementedError,
            "write me: #{text}"
        end
      end
      stub_llm({ "summary" => "a" }, { "summary" => "b" })

      expect(klass.new.from_block("x").summary).to eq("a")
      expect(klass.new.multi_line("x").summary).to eq("b")
    end

    it "falls back to the LLM when a prepended module's stub is the implementation" do
      stub = Module.new { def call(text) = raise(NotImplementedError) }
      klass = Class.new do
        prepend stub
        include Squishling

        purpose "Summarize."
        output_schema { string :summary }
      end
      stub_llm({ "summary" => "short" })

      expect(klass.call("long text").summary).to eq("short")
    end

    describe "a NotImplementedError from called code" do
      let(:abstract_base) { Class.new { def parse(_value) = raise(NotImplementedError, "abstract") } }
      let(:klass) do
        base = abstract_base
        Class.new do
          include Squishling

          purpose "Parse."
          output_schema { string :parsed }
          squish :via_object, :via_block, :via_helper

          define_method(:via_object) { |ssn| base.new.parse(ssn) }
          define_method(:via_block) { |ssn| proc { raise NotImplementedError, ssn }.call }
          define_method(:via_helper) { |ssn| helper(ssn) }

          def helper(_value) = raise(NotImplementedError)
        end
      end

      %i[via_object via_block via_helper].each do |name|
        it "propagates from #{name} and sends nothing to the provider" do
          chats = stub_llm({ "parsed" => "x" })

          expect { klass.new.public_send(name, "123-45-6789") }.to raise_error(NotImplementedError)
          expect(chats).to be_empty
        end
      end

      it "propagates when a stub sits behind a user super chain" do
        parent = Class.new { def call(text) = raise(NotImplementedError, text) }
        child = Class.new(parent) do
          include Squishling

          purpose "Parse."
          output_schema { string :parsed }

          def call(text) = super + text
        end
        chats = stub_llm({ "parsed" => "x" })

        expect { child.new.call("secret") }.to raise_error(NotImplementedError, "secret")
        expect(chats).to be_empty
      end
    end

    it "relies on the implementation lambda being one frame above the method" do
      caught = nil
      klass = Class.new do
        include Squishling

        purpose "Parse."
        output_schema { string :parsed }

        define_method(:call) { |text| raise NotImplementedError, text }
      end
      allow(Squishling::Wrapper).to receive(:stub?).and_wrap_original do |original, error|
        caught = error
        original.call(error)
      end
      stub_llm({ "parsed" => "x" })

      klass.new.call("x")

      expect(caught.backtrace_locations[1].absolute_path).to eq(Squishling::Wrapper.const_get(:FILE, false))
    end

    it "fails closed when the error carries no backtrace locations" do
      error = NotImplementedError.new("stub")

      expect(Squishling::Wrapper.stub?(error)).to be(false)
      expect(Squishling::Wrapper.stub?(error.tap { |e| e.set_backtrace(["wrapper.rb:1"]) })).to be(false)
    end

    it "does not take an error raised outside the wrapper's frames for a stub" do
      error = begin
        raise NotImplementedError, "helper"
      rescue NotImplementedError => e
        e
      end

      expect(Squishling::Wrapper.stub?(error)).to be(false)
    end

    it "falls back to the LLM when a stub in a squished parent is reached through super" do
      parent = Class.new do
        include Squishling

        purpose "Parse."
        output_schema { string :parsed }

        def call(text) = raise(NotImplementedError, text)
      end
      child = Class.new(parent) { def call(text) = super.then { |result| result } }
      stub_llm({ "parsed" => "x" })

      expect(child.new.call("x").parsed).to eq("x")
    end

    it "propagates a stub raised after squish! instead of making a second LLM call" do
      klass = Class.new do
        include Squishling

        purpose "Parse."
        output_schema { string :parsed }

        def call(text)
          squish!
          raise NotImplementedError, text
        end
      end
      chats = stub_llm({ "parsed" => "x" }, { "parsed" => "y" })

      expect { klass.new.call("x") }.to raise_error(NotImplementedError, "x")
      expect(chats.size).to eq(1)
    end

    it "falls back to the LLM when the method is not defined at all" do
      klass = Class.new do
        include Squishling

        purpose "Summarize."
        output_schema { string :summary }
      end
      stub_llm({ "summary" => "short" })

      expect(klass.call(text: "x").summary).to eq("short")
    end

    it "evaluates the predicate against the instance" do
      klass = Class.new do
        include Squishling

        purpose "Echo."
        output_schema { string :value }
        squish_when { @elastic }

        def initialize(elastic) = @elastic = elastic
        def call = { value: "ruby" }
      end
      stub_llm({ "value" => "llm" })

      expect(klass.new(false).call.value).to eq("ruby")
      expect(klass.new(true).call.value).to eq("llm")
    end
  end

  describe "squish for named methods" do
    let(:triager) do
      Class.new do
        include Squishling

        purpose "Default purpose."
        squish_context :customer_tier, :product

        squish :triage, purpose: "Triage the ticket.", model: "triage-model" do
          string :priority, enum: %w[low med high]
          string :team
        end

        def initialize(customer_tier:, product:, db: nil)
          @customer_tier = customer_tier
          @product = product
          @db = db
        end

        attr_reader :customer_tier

        def triage(ticket_text, urgent: false) = raise(NotImplementedError)
      end
    end

    it "uses per-method purpose, schema and model, and sends opt-in context" do
      chats = stub_llm({ "priority" => "high", "team" => "platform" })

      result = triager.new(customer_tier: "enterprise", product: "API", db: Object.new).triage("down!", urgent: true)

      expect(result.to_h).to eq(priority: "high", team: "platform")
      chat = chats.first
      expect(chat.model).to eq("triage-model")
      expect(chat.instructions).to start_with("Triage the ticket.")
      expect(JSON.parse(chat.messages.first)).to eq(
        "arguments" => { "ticket_text" => "down!", "urgent" => true },
        "context" => { "customer_tier" => "enterprise", "product" => "API" }
      )
    end

    it "wraps methods regardless of whether squish comes before or after def" do
      klass = Class.new do
        include Squishling

        def shout(word) = { word: word.upcase }
        squish :shout, purpose: "Shout." do
          string :word
        end
      end
      stub_llm

      expect(klass.new.shout("hi").word).to eq("HI")
    end
  end

  describe "output schemas" do
    it "accepts a raw JSON Schema hash" do
      klass = Class.new do
        include Squishling

        purpose "Classify."
        output_schema({ type: "object", properties: { label: { type: "string" } }, required: ["label"],
                        additionalProperties: false })
      end
      chats = stub_llm({ "label" => "spam" })

      expect(klass.call(text: "buy now").label).to eq("spam")
      expect(chats.first.schema).to include("strict" => true)
      expect(chats.first.schema["schema"]).to include("type" => "object")
    end

    it "always requests strict output from RubyLLM" do
      payload = Squishling::Schema.new(Schematist::Schema.create { string :label }).llm_schema

      expect(payload["strict"]).to be(true)
      expect(payload["schema"]).not_to have_key("strict")
      expect(RubyLLM::Chat.allocate.send(:normalize_schema_payload, payload)).to include(strict: true)
    end

    it "keeps strict on even for schemas RubyLLM 2.0 would otherwise send non-strict" do
      # RubyLLM 2.0 sends a schema with optional properties non-strict unless strict is explicit.
      schema = Schematist::Schema.create do
        string :label
        optional(:note) { string }
      end
      payload = Squishling::Schema.new(schema).llm_schema

      expect(RubyLLM::Chat.allocate.send(:normalize_schema_payload, payload)).to include(strict: true)
    end

    it "rejects non-strict schemas" do
      raw = { type: "object", properties: { label: { type: "string" } } }

      [raw.merge(strict: false), { name: "x", schema: raw, strict: false }].each do |schema|
        expect { Squishling::Schema.new(schema) }
          .to raise_error(Squishling::ConfigurationError, /only supports strict/)
      end
    end

    it "rejects a non-strict class schema when the method is invoked" do
      expect do
        Class.new do
          include Squishling

          output_schema({ type: "object", properties: {}, strict: false })
          purpose "x"
        end.call
      end.to raise_error(Squishling::ConfigurationError, /only supports strict/)
    end

    it "accepts explicitly strict schemas, top-level and nested" do
      raw = { type: "object", properties: { label: { type: "string" } }, required: ["label"],
              additionalProperties: false }

      [raw.merge(strict: true), { name: "x", schema: raw.merge(strict: true) }].each do |schema|
        payload = Squishling::Schema.new(schema).llm_schema
        expect(payload["strict"]).to be(true)
        expect(payload["schema"]).not_to have_key("strict")
      end
    end

    it "lets a top-level strict flag win over one inside the schema, as RubyLLM does" do
      raw = { type: "object", properties: {}, required: [], additionalProperties: false, strict: false }

      expect { Squishling::Schema.new({ name: "x", schema: raw, strict: true }) }.not_to raise_error
    end

    it "passes a schema's title and description to RubyLLM" do
      schema = Class.new(Schematist::Schema) do
        description "A label"
        string :label
      end
      payload = Squishling::Schema.new(schema).llm_schema

      expect(payload).to include("description" => "A label", "strict" => true)
      expect(payload).to have_key("name")
    end

    it "keeps per-field descriptions, including on optional fields, without changing validation or typing" do
      schema = Squishling::Schema.new(Schematist::Schema.create do
        string :label, enum: %w[a b], description: "A short label."
        array :tags, of: :string, description: "Lowercase tags."
        optional(:regex, description: "The proposed regex source, without delimiters or flags.") { string }
      end)
      properties = schema.llm_schema["schema"]["properties"]

      expect(properties["label"]).to include("description" => "A short label.", "enum" => %w[a b])
      expect(properties["tags"]).to include("description" => "Lowercase tags.", "type" => "array")
      expect(properties["regex"]).to include(
        "description" => "The proposed regex source, without delimiters or flags.",
        "anyOf" => [{ "type" => "string" }, { "type" => "null" }]
      )
      expect(schema.llm_schema).to include("strict" => true)
      expect(schema.llm_schema["schema"]["required"]).to include("label", "tags", "regex")
      expect(schema.validate({ "label" => "a", "tags" => [], "regex" => nil })).to be_empty
      expect(schema.build({ "label" => "a", "tags" => [], "regex" => nil }, squished: true).regex).to be_nil
    end

    it "omits name and description for a bare hash so RubyLLM supplies its defaults" do
      bare = { type: "object", properties: {}, required: [], additionalProperties: false }
      payload = Squishling::Schema.new(bare).llm_schema

      expect(payload.keys).to contain_exactly("schema", "strict")
      expect(RubyLLM::Chat.allocate.send(:normalize_schema_payload, payload)).to include(name: "response")
    end

    it "validates data without the strict keyword in the JSON Schema" do
      schema = Squishling::Schema.new(Schematist::Schema.create { string :label })

      expect(schema.json_schema).not_to have_key("strict")
      expect(schema.validate({ "label" => "ok" })).to be_empty
      expect(schema.validate({ "label" => 1 })).not_to be_empty
    end

    it "accepts a Schematist::Schema subclass" do
      schema = Class.new(Schematist::Schema) { string :label }
      klass = Class.new do
        include Squishling

        purpose "Classify."
        output_schema schema
      end
      stub_llm({ "label" => "ham" })

      expect(klass.call(text: "hello").label).to eq("ham")
    end

    it "parses JSON string responses" do
      stub_llm(JSON.generate(llm_invoice))

      expect(invoice_parser.call(client_name: "globex", data: "").invoice_number).to eq("INV-42")
    end
  end

  describe "result with a value that is false or nil" do
    it "builds a boolean or nullable result from false and nil, as it does from any other value" do
      boolean = Class.new do
        include Squishling

        purpose "Is it urgent?"
        output_schema({ "type" => "boolean" })

        def call(urgent:) = result(urgent)
      end
      nullable = Class.new do
        include Squishling

        purpose "A note, or nothing."
        output_schema({ "type" => %w[string null] })

        def call(note:) = result(note)
      end

      expect(boolean.call(urgent: false)).to be(false)
      expect(boolean.call(urgent: true)).to be(true)
      expect(nullable.call(note: nil)).to be_nil
    end

    it "still builds an object result from keywords, a Hash, or nothing, and refuses two values" do
      klass = Class.new do
        include Squishling

        purpose "Name it."
        output_schema { string :name }

        def call(how:)
          case how
          when :keywords then result(name: "a")
          when :hash then result({ name: "b" })
          else result({ name: "c" }, { name: "d" })
          end
        end
      end

      expect(klass.call(how: :keywords).name).to eq("a")
      expect(klass.call(how: :hash).name).to eq("b")
      expect { klass.call(how: :two) }.to raise_error(ArgumentError, /one value or keywords, got 2/)
    end
  end

  describe "typed results" do
    it "builds nested Data objects with hash access and deep to_h" do
      stub_llm(llm_invoice)

      result = invoice_parser.call(client_name: "globex", data: "")

      expect(result).to be_a(Data)
      expect(result.line_items.first.description).to eq("Widgets")
      expect(result[:total]).to eq(1250.0)
      expect(result.to_h).to eq(invoice_number: "INV-42", total: 1250.0,
        line_items: [{ description: "Widgets", amount: 1250.0 }])
    end

    it "returns the same result class from both paths" do
      stub_llm(llm_invoice)

      deterministic = invoice_parser.call(client_name: "acme", data: "1")
      elastic = invoice_parser.call(client_name: "globex", data: "")

      expect(deterministic.class).to equal(elastic.class)
      expect(deterministic.line_items.first.class).to equal(elastic.line_items.first.class)
    end

    it "coerces and validates plain hashes returned by the deterministic path" do
      klass = Class.new do
        include Squishling

        purpose "x"
        output_schema { integer :count }

        def call(valid:) = valid ? { count: 3 } : { count: "three" }
      end

      expect(klass.call(valid: true).count).to eq(3)
      expect { klass.call(valid: false) }.to raise_error(Squishling::InvalidOutputError, /Deterministic/)
    end

    it "rejects deterministic returns that aren't the schema's object" do
      [nil, "three", [3], Object.new, :three, { count: Float::NAN }].each do |value|
        klass = Class.new do
          include Squishling

          purpose "x"
          output_schema { integer :count }

          define_method(:call) { value }
        end

        expect { klass.call }.to raise_error(Squishling::InvalidOutputError, /Deterministic/)
      end
    end

    it "lets an override wrap a plain value returned by super" do
      base = Class.new do
        include Squishling

        purpose "x"
        output_schema { integer :count }

        def call(text:) = text.size
      end
      sub = Class.new(base) do
        def call(text:) = { count: super }
      end

      expect(sub.call(text: "four").count).to eq(4)
      expect { base.call(text: "four") }.to raise_error(Squishling::InvalidOutputError, /Deterministic/)
    end

    it "passes through a result of its own class" do
      klass = Class.new do
        include Squishling

        purpose "x"
        output_schema { integer :count }

        def call = result(count: 3)
      end

      expect(klass.call).to be_a(Data)
      expect(klass.call.count).to eq(3)
    end

    it "re-validates a result built from a different schema" do
      other = Class.new do
        include Squishling

        purpose "x"
        output_schema { integer :count }

        def call = { count: 3 }
      end
      mismatched = Class.new do
        include Squishling

        purpose "x"
        output_schema { string :count }

        def call = { count: "three" }
      end
      target = Class.new do
        include Squishling

        purpose "x"
        output_schema { integer :count }

        define_method(:call) { |source:| source.call }
      end

      converted = target.call(source: other.new)

      expect(converted.count).to eq(3)
      expect(converted.class).to equal(target.call(source: other.new).class)
      expect(converted.class).not_to equal(other.call.class)
      expect { target.call(source: mismatched.new) }.to raise_error(Squishling::InvalidOutputError, /Deterministic/)
    end

    it "validates deterministic returns against a non-object root schema" do
      klass = Class.new do
        include Squishling

        purpose "x"
        output_schema { array :tags, of: :string }

        def call(valid:) = valid ? { tags: %w[a b] } : nil
      end
      array_root = Class.new do
        include Squishling

        squish(:names, purpose: "x") { array(of: :string) }

        def names(valid:) = valid ? %w[a b] : "a"
      end

      expect(klass.call(valid: true).tags).to eq(%w[a b])
      expect { klass.call(valid: false) }.to raise_error(Squishling::InvalidOutputError, /Deterministic/)
      expect(array_root.new.names(valid: true)).to eq(%w[a b])
      expect { array_root.new.names(valid: false) }.to raise_error(Squishling::InvalidOutputError, /Deterministic/)
    end
  end

  describe "invalid LLM output" do
    it "retries with the validation errors when a step has two attempts, then succeeds" do
      invoice_parser.squishling(escalation: [{ model: "m", attempts: 2 }])
      chats = stub_llm({ "invoice_number" => 5 }, llm_invoice)

      expect(invoice_parser.call(client_name: "globex", data: "").total).to eq(1250.0)
      expect(chats.first.messages.last).to include("Your previous response was rejected")
    end

    it "raises after exhausting the escalation" do
      Squishling.configure { |c| c.default_escalation = [{ model: "m", attempts: 3 }] }
      chats = stub_llm("not json", { "total" => "x" }, { "total" => "y" })

      expect { invoice_parser.call(client_name: "globex", data: "") }
        .to raise_error(Squishling::InvalidOutputError) { |e| expect(e.raw).to eq("total" => "y") }
      expect(chats.first.messages.size).to eq(3)
    end
  end

  describe "model resolution" do
    def model_used(klass)
      chats = stub_llm({ "value" => "v" })
      klass.call
      chats.first.model
    end

    let(:base) do
      Class.new do
        include Squishling

        purpose "x"
        output_schema { string :value }
      end
    end

    it "uses the universal default model" do
      Squishling.configure { |c| c.default_model = "universal" }
      expect(model_used(base)).to eq("universal")
    end

    it "prefers the class model over the universal default" do
      Squishling.configure { |c| c.default_model = "universal" }
      base.squishling(model: "class-model")
      expect(model_used(base)).to eq("class-model")
    end

    it "defers to RubyLLM's default when none is set" do
      expect(model_used(base)).to be_nil
    end
  end

  describe "provider resolution" do
    def chat_for(klass, method = :call)
      chats = stub_llm({ "value" => "v" })
      klass.new.public_send(method)
      chats.first
    end

    let(:base) do
      Class.new do
        include Squishling

        purpose "x"
        output_schema { string :value }
      end
    end

    it "sends no provider when none is declared" do
      base.squishling(model: "claude-haiku-4-5")

      expect(chat_for(base).provider).to be_nil
    end

    it "uses the configured default provider with the default model" do
      Squishling.configure do |c|
        c.default_model = "gpt-unknown"
        c.default_provider = :openai
      end

      expect(chat_for(base).provider).to eq(:openai)
    end

    it "keeps a provider paired with the model declared at the same level" do
      base.squishling(model: "gpt-unknown", provider: :openai)
      base.squish(:quick, model: "claude-haiku-4-5") { string :value }
      chat = chat_for(base, :quick)

      expect(chat.model).to eq("claude-haiku-4-5")
      expect(chat.provider).to be_nil
    end

    it "accepts a per-method provider" do
      base.squish(:luna, model: "gpt-unknown", provider: :openai) { string :value }

      expect(chat_for(base, :luna).provider).to eq(:openai)
    end

    it "inherits the class provider in subclasses" do
      base.squishling(model: "gpt-unknown", provider: :openai)

      expect(chat_for(Class.new(base)).provider).to eq(:openai)
    end

    it "inherits the model and provider together when a subclass only changes something else" do
      base.squishling(model: "gpt-unknown", provider: :openai)
      child = Class.new(base) { squishling params: { temperature: 0.2 } }
      chat = chat_for(child)

      expect(chat.model).to eq("gpt-unknown")
      expect(chat.provider).to eq(:openai)
    end

    it "doesn't give a subclass's own model its parent's provider" do
      base.squishling(model: "gpt-unknown", provider: :openai)
      child = Class.new(base) { squishling model: "claude-haiku-4-5" }
      chat = chat_for(child)

      expect(chat.model).to eq("claude-haiku-4-5")
      expect(chat.provider).to be_nil
    end

    it "doesn't give a subclass's own escalation its parent's provider" do
      base.squishling(model: "gpt-unknown", provider: :openai)
      child = Class.new(base) { squishling escalation: ["claude-haiku-4-5", "claude-sonnet-5-5"] }

      expect(chat_for(child).provider).to be_nil
    end

    it "drops the provider when the same class later declares a model without one" do
      base.squishling(model: "gpt-unknown", provider: :openai)
      base.squishling(model: "claude-haiku-4-5")

      expect(chat_for(base).provider).to be_nil
    end

    it "accepts a provider after the class's own model, in a later call" do
      base.squishling(model: "gpt-unknown")
      base.squishling(provider: :openai)

      expect(chat_for(base).provider).to eq(:openai)
    end

    it "raises instead of ignoring a class provider with no model declared on that class" do
      expect { base.squishling(provider: :azure) }
        .to raise_error(Squishling::ConfigurationError, /provider: needs a model: or escalation:/)
      expect { Class.new(base) { squishling provider: :azure } }
        .to raise_error(Squishling::ConfigurationError, /provider: needs a model: or escalation:/)
    end

    it "raises for a subclass's provider alone even when its parent declared a model" do
      base.squishling(model: "gpt-unknown", provider: :openai)

      expect { Class.new(base) { squishling provider: :azure } }
        .to raise_error(Squishling::ConfigurationError, /provider: needs a model: or escalation:/)
    end

    it "raises instead of ignoring a per-method provider with no model, even in a class that has one" do
      expect { base.squish(:luna, provider: :openai) { string :value } }
        .to raise_error(Squishling::ConfigurationError, /squish: provider: needs a model: or escalation:/)

      base.squishling(model: "gpt-unknown")

      expect { base.squish(:luna, provider: :openai) { string :value } }
        .to raise_error(Squishling::ConfigurationError, /squish: provider: needs a model: or escalation:/)
    end

    it "accepts a provider beside an escalation, on the class and on a method" do
      base.squishling(escalation: ["gpt-unknown", "gpt-unknown-2"], provider: :openai)
      base.squish(:luna, escalation: ["gpt-unknown"], provider: :openai) { string :value }

      expect(chat_for(base).provider).to eq(:openai)
      expect(chat_for(base, :luna).provider).to eq(:openai)
    end
  end

  describe "inheritance" do
    let(:parent) do
      Class.new do
        include Squishling

        squishling model: "parent-model", purpose: "Parent."
        output_schema { string :value }
        squish_when { |mode:| mode == :llm }

        def call(**) = { value: "parent" }
      end
    end

    it "inherits settings and routes subclass overrides" do
      child = Class.new(parent) do
        def call(**) = { value: "child" }
      end
      chats = stub_llm({ "value" => "llm" })

      expect(child.call(mode: :ruby).value).to eq("child")
      expect(child.call(mode: :llm).value).to eq("llm")
      expect(chats.first.model).to eq("parent-model")
    end

    it "routes once when a subclass override calls super" do
      child = Class.new(parent) do
        def call(mode:) = super.to_h.merge(value: "child+#{super.value}")
      end
      chats = stub_llm

      expect(child.call(mode: :ruby).value).to eq("child+parent")
      expect(chats).to be_empty
    end

    it "routes once through a chain of super calls" do
      child = Class.new(parent) { def call(mode:) = { value: "child+#{super.value}" } }
      grandchild = Class.new(child) { def call(mode:) = { value: "grandchild+#{super.value}" } }
      chats = stub_llm({ "value" => "llm" })

      expect(grandchild.call(mode: :ruby).value).to eq("grandchild+child+parent")
      expect(grandchild.call(mode: :llm).value).to eq("llm")
      expect(chats.size).to eq(1)
    end

    it "routes a subclass that doesn't override the method" do
      chats = stub_llm({ "value" => "llm" })

      expect(Class.new(parent).call(mode: :ruby).value).to eq("parent")
      expect(Class.new(parent).call(mode: :llm).value).to eq("llm")
      expect(chats.size).to eq(1)
    end

    it "routes each recursive call on its own, including from a parent reached through super" do
      recursive = Class.new(parent) do
        squish_when { |depth: 0, **| depth == 2 }

        def call(mode:, depth: 0)
          return { value: "#{mode} leaf" } if depth == 2

          { value: "#{depth}>#{call(mode:, depth: depth + 1).value}" }
        end
      end
      child = Class.new(recursive) { def call(**) = super }
      chats = stub_llm({ "value" => "llm" })

      expect(child.call(mode: :ruby).value).to eq("0>1>llm")
      expect(chats.size).to eq(1)
      expect(JSON.parse(chats.first.messages.first)["arguments"]).to eq("mode" => "ruby", "depth" => 2)
    end

    describe "squished methods that call each other" do
      let(:pair) do
        Class.new do
          include Squishling

          purpose "Answer."
          output_schema { string :value }

          squish :inner, when: ->(**) { true } do
            string :value
          end
          squish :outer, when: ->(**) { false } do
            string :value
          end

          def inner(text) = { value: "ruby inner #{text}" }
          def outer(text) = { value: "outer>#{inner(text).value}" }
        end
      end

      it "routes a squished method called from another's Ruby implementation on its own" do
        chats = stub_llm({ "value" => "llm" })

        expect(pair.new.outer("x").value).to eq("outer>llm")
        expect(chats.size).to eq(1)
        expect(JSON.parse(chats.first.messages.first)["arguments"]).to eq("text" => "x")
      end

      it "routes a squished method called while another decides whether to go to the LLM" do
        pair.squish :outer, when: ->(**) { inner("probe").value == "llm" } do
          string :value
        end
        chats = stub_llm({ "value" => "llm" }, { "value" => "llm outer" })

        expect(pair.new.outer("x").value).to eq("llm outer")
        expect(chats.size).to eq(2)
        expect(JSON.parse(chats.first.messages.first)["arguments"]).to eq("text" => "probe")
      end

      it "routes the same method called on another instance while a call decides whether to go to the LLM" do
        probing = Class.new do
          include Squishling

          purpose "Answer."
          output_schema { string :value }
          squish_when { |inner: false, **| inner || self.class.new.call(inner: true).value == "llm" }

          def call(inner: false) = { value: inner ? "ruby inner" : "ruby outer" }
        end
        chats = stub_llm({ "value" => "llm" }, { "value" => "llm outer" })

        expect(probing.call.value).to eq("llm outer")
        expect(chats.size).to eq(2)
      end
    end
  end

  describe "configuration errors" do
    it "requires purpose for the elastic path" do
      klass = Class.new do
        include Squishling

        output_schema { string :value }
      end
      stub_llm

      expect { klass.call }.to raise_error(Squishling::ConfigurationError, /purpose/)
    end

    it "rejects inclusion into a module" do
      expect { Module.new { include Squishling } }.to raise_error(Squishling::ConfigurationError)
    end
  end
end
