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

    it "cuts one long message, so a message can't carry what the count cap lets through" do
      chats = stub_llm({ "name" => "Ada" })
      klass = rejecting do
        squish_validate(both_paths: true) { |result, **| "x" * 2_000 if result.name == "draft" }
        define_method(:call) { |record:| { name: record } }
      end

      klass.call(record: "draft")

      message = body(chats.first)["hardened_failure_messages"].first
      expect(message).to eq("#{'x' * described_class::MAX_MESSAGE_CHARS}...")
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

  describe "the message it rides in" do
    it "survives an escalation to a new step, and a test reads it back through the forwarded text" do
      llm = fake_squishling do |script|
        script.step("a").reply(name: nil) # rejected: not a string
        script.step("b").reply(name: "Ada")
      end
      klass = rejecting { squishling escalation: [{ model: "a" }, { model: "b" }] }

      expect(klass.call(record: "Ada").name).to eq("Ada")

      second = llm.requests.last
      expect(second.forwarded_rejected).not_to be_nil
      expect(second.messages.first[:content]).to start_with(described_class::NOTE)
      expect(second.hardened_failure_result).to eq("nope" => "Ada")
    end

    it "goes to every sample of a squishsum, and not to the judge" do
      chats = stub_llm({ "name" => "Ada" }, { "name" => "Ada" })
      klass = rejecting { squishling harness: :squishsum }

      expect(klass.call(record: "Ada").name).to eq("Ada")

      expect(chats.map { |chat| chat.messages.first }).to all(start_with(described_class::NOTE))
    end

    it "is part of what Testing.preview would send only for a call that has a failure to tell" do
      preview = Squishling::Testing.preview(rejecting, record: "Ada")

      expect(preview[:user_message]).to start_with('{"arguments"')
    end

    it "is in the squawk input, without the note, and not in what a judge is shown" do
      reports = []
      Squishling.config.squawk = ->(metadata:, **) { reports << metadata }
      stub_llm({ "name" => "Ada" })

      rejecting.call(record: "Ada")

      input = JSON.parse(reports.first[:input])
      expect(input.keys).to eq(%w[hardened_failure_messages hardened_failure_result arguments])
      expect(described_class::KEYS).to all(satisfy { |key| input.key?(key) })
    end
  end

  describe "a hardened return that can't be sent" do
    it "reads a subclass of a core type as plain data, never through its own to_json" do
      chats = stub_llm({ "name" => "Ada" })
      leaky = Class.new(Hash) { def to_json(*) = '"LEAK"' }
      klass = rejecting do
        define_method(:call) { |**| leaky.new.merge!(secret: "s3cret") }
      end

      klass.call(record: "Ada")

      expect(body(chats.first)["hardened_failure_result"]).to eq("secret" => "s3cret")
      expect(chats.first.messages.first).not_to include("LEAK")
    end

    it "leaves out a cyclic result instead of overflowing the stack" do
      chats = stub_llm({ "name" => "Ada" })
      klass = rejecting do
        define_method(:call) do |**|
          cyclic = { name: 1 }
          cyclic[:self] = cyclic
          cyclic
        end
      end

      expect(klass.call(record: "Ada").name).to eq("Ada")
      expect(body(chats.first)).not_to have_key("hardened_failure_result")
      expect(body(chats.first)).to have_key("hardened_failure_messages")
    end

    it "sends a result at the deepest level the input pipeline takes, and leaves out one level more" do
      chats = stub_llm({ "name" => "Ada" }, { "name" => "Ada" })
      nested = ->(levels) { (2..levels).reduce({ name: 1 }) { |inner, _| { name: inner } } }

      rejecting { define_method(:call) { |**| nested.call(99) } }.call(record: "Ada")
      rejecting { define_method(:call) { |**| nested.call(100) } }.call(record: "Ada")

      expect(body(chats.first)).to have_key("hardened_failure_result")
      expect(body(chats.last)).not_to have_key("hardened_failure_result")
    end

    it "leaves out a result nested past JSON's limit" do
      chats = stub_llm({ "name" => "Ada" })
      deep = (1..150).reduce(1) { |inner, _| { name: inner } }
      klass = rejecting { define_method(:call) { |**| deep } }

      klass.call(record: "Ada")

      expect(body(chats.first)).not_to have_key("hardened_failure_result")
    end
  end
end
