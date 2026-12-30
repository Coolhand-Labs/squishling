# frozen_string_literal: true

require "squishling/testing"

RSpec.describe Squishling::FailureContext do
  include Squishling::Testing::RSpec

  # The first user message's JSON body, without the note that opens it.
  def body(chat) = JSON.parse(described_class.strip(chat.messages.first))

  # A parser whose hardened path returns a hash the schema rejects, and that hands the call off under both_paths.
  def rejecting(&)
    Class.new do
      include Squishling

      purpose "Parse the record."
      output_schema { string :name }
      squish_validate(both_paths: true)
      def self.to_s = "Parser"
      def call(record:) = { nope: record }

      class_eval(&) if block_given?
    end
  end

  # A document parser, guarded by a built-in guard and a block.
  def guarded(&)
    Class.new do
      include Squishling

      purpose "Parse the record."
      output_schema { string :name }
      def self.to_s = "Parser"
      squish_when Squishling::Guards.unrecognized_lines(:record, known: [/\AName: /])
      def call(record:) = { name: record }

      class_eval(&) if block_given?
    end
  end

  describe "a rejected hardened return" do
    it "is sent by default, ahead of the input, in the user message" do
      chats = stub_llm({ "name" => "Ada" })

      rejecting.call(record: "Ada")

      expect(chats.first.messages.first).to start_with(described_class::NOTE)
      expect(body(chats.first).keys).to eq(%w[hardened_failure_messages hardened_failure_result arguments])
      expect(body(chats.first)["hardened_failure_result"]).to eq("nope" => "Ada")
    end

    it "is turned off for a class with squish_failure_context false, which then sends the plain input" do
      chats = stub_llm({ "name" => "Ada" })

      rejecting { squish_failure_context false }.call(record: "Ada")

      expect(chats.first.messages.first).to start_with('{"arguments"')
    end

    it "is turned off for every class by config.failure_context, and a class can turn it back on" do
      Squishling.config.failure_context = false
      chats = stub_llm({ "name" => "Ada" }, { "name" => "Ada" })

      rejecting.call(record: "Ada")
      rejecting { squish_failure_context true }.call(record: "Ada")

      expect(body(chats.first).keys).to eq(%w[arguments])
      expect(body(chats.last)).to have_key("hardened_failure_messages")
    end

    it "is inherited, and a subclass may decide otherwise" do
      chats = stub_llm({ "name" => "Ada" }, { "name" => "Ada" })
      parent = rejecting { squish_failure_context false }

      Class.new(parent).call(record: "Ada")
      Class.new(parent) { squish_failure_context true }.call(record: "Ada")

      expect(body(chats.first).keys).to eq(%w[arguments])
      expect(body(chats.last)).to have_key("hardened_failure_messages")
    end

    it "has its result cut at config.failure_context_max_result_chars" do
      Squishling.config.failure_context_max_result_chars = 12
      chats = stub_llm({ "name" => "Ada" })

      rejecting.call(record: "a" * 50)

      expect(body(chats.first)["hardened_failure_result"]).to eq("{\"nope\":\"aaa...")
    end

    it "has its messages cut at config.failure_context_max_messages" do
      Squishling.config.failure_context_max_messages = 2
      chats = stub_llm({ "name" => "Ada" })

      rejecting { define_method(:call) { |record:| { name: record, a: 1, b: 2, c: 3 } } }.call(record: "Ada")

      messages = body(chats.first)["hardened_failure_messages"]
      expect(messages.size).to eq(3)
      expect(messages.last).to match(/\.\.\. and \d+ more messages/)
    end

    it "refuses a setting that isn't one" do
      expect { Squishling.config.failure_context = nil }
        .to raise_error(Squishling::ConfigurationError, /failure_context/)
      expect { Squishling.config.failure_context_max_messages = 0 }
        .to raise_error(Squishling::ConfigurationError, /failure_context_max_messages must be a positive Integer/)
      expect { Squishling.config.failure_context_max_result_chars = "10" }
        .to raise_error(Squishling::ConfigurationError, /failure_context_max_result_chars/)
      expect { rejecting { squish_failure_context :no } }
        .to raise_error(Squishling::ConfigurationError, /squish_failure_context must be true or false/)
    end
  end

  describe "a guard" do
    it "tells the LLM which input the built-in guard distrusts, never its value, and sends no result" do
      chats = stub_llm({ "name" => "Ada" })

      guarded.call(record: "secret line")

      expect(chats.first.messages.first).to start_with(described_class::GUARD_NOTE)
      expect(body(chats.first)).to include("hardened_failure_messages" => [a_string_starting_with("record: ")])
      expect(body(chats.first)).not_to have_key("hardened_failure_result")
      expect(chats.first.messages.first.scan("secret line").size).to eq(1)
    end

    it "says nothing for a block, which has nothing to say" do
      chats = stub_llm({ "name" => "Ada" })
      klass = Class.new do
        include Squishling

        purpose "Parse."
        output_schema { string :name }
        squish_when { |record:| record == "route" }
        def call(record:) = { name: record }
      end

      klass.call(record: "route")

      expect(chats.first.messages.first).to start_with('{"arguments"')
    end

    it "sends nothing when the guard doesn't fire" do
      chats = stub_llm

      expect(guarded.call(record: "Name: Ada").squished?).to be(false)
      expect(chats).to be_empty
    end

    it "follows the class's setting over the config's, both ways" do
      chats = stub_llm({ "name" => "A" }, { "name" => "B" })

      guarded { squish_failure_context false }.call(record: "x")
      Squishling.config.failure_context = false
      guarded { squish_failure_context true }.call(record: "x")

      expect(body(chats.first).keys).to eq(%w[arguments])
      expect(body(chats.last)).to have_key("hardened_failure_messages")
    end
  end

  describe "with experiments" do
    let(:klass) do
      Class.new do
        include Squishling

        squishling model: "sonnet"
        purpose "Parse the record."
        output_schema { string :name }
        squish_validate(both_paths: true)
        def self.to_s = "Parser"
        squish_experiment(:streaming) do
          hypothesis "The streaming parser is faster", lowers: :latency
          window ends_at: "2999-01-01"
          challenger traffic_percent: 50, implementation: :alt
        end

        def call(record:) = { name: record }
        def alt(record:) = { nope: record }
      end
    end

    it "tells the LLM about a challenger implementation's rejected return, on the challenger's arm" do
      llm = fake_squishling { |script| script.step(arm: :challenger).reply(name: "Ada") }

      answer = with_challenger(klass, :streaming) { klass.call(record: "Ada") }

      expect(answer.name).to eq("Ada")
      request = llm.requests.first
      expect(request.arm).to eq(:challenger)
      expect(request.hardened_failure_result).to eq("nope" => "Ada")
      expect(request.hardened_failure_messages).to all(be_a(String))
    end

    it "sends nothing for a champion call the hardened path answered" do
      llm = fake_squishling { |script| script.step.reply(name: "x") }

      expect(with_champion(klass, :streaming) { klass.call(record: "Ada") }.squished?).to be(false)
      expect(llm.requests).to be_empty
    end
  end

  describe "with the test framework" do
    it "shows a test the failure context the model was sent" do
      llm = fake_squishling { |script| script.step.reply(name: "Ada") }

      rejecting.call(record: "Ada")

      request = llm.requests.first
      expect(request.hardened_failure_result).to eq("nope" => "Ada")
      expect(request.hardened_failure_messages).to be_a(Array)
      expect(request.arguments).to eq("record" => "Ada")
    end

    it "reads a call with none as nil" do
      llm = fake_squishling { |script| script.step.reply(name: "Ada") }

      rejecting { squish_failure_context false }.call(record: "Ada")

      expect(llm.requests.first.hardened_failure_messages).to be_nil
    end
  end
end
