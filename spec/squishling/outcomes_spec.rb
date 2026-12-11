# frozen_string_literal: true

require "squishling/testing"

RSpec.describe Squishling::Outcomes do
  include Squishling::Testing::RSpec

  # An outer-loop agent that takes outcomes (and, like any, wraps a request).
  let(:agent_class) do
    Class.new do
      attr_reader :outcomes

      def initialize = @outcomes = []
      def around(_call) = yield

      def outcome(outcome) = @outcomes << outcome
    end
  end
  let(:agent) { agent_class.new }

  let(:klass) do
    Class.new do
      include Squishling

      squishling escalation: [{ model: "test-model", attempts: 2 }], apprentice_mode: true
      purpose "Triage the ticket."
      output_schema do
        string :priority
        optional(:team) { string }
      end

      def self.to_s = "Triage"

      def call(text:) = squishling_result(priority: text.include?("down") ? "high" : "low", team: nil)
    end
  end

  def sole(list)
    expect(list.size).to eq(1)
    list.first
  end

  describe "arguments" do
    before { Squishling.configure { |config| config.outer_loop_agent = agent } }

    it "tells an outer-loop agent that takes outcomes, with the answers as plain JSON data" do
      llm = klass.call(text: "ok")

      expect(Squishling.record_outcome(request_id: "ticket-1.2", chosen: { priority: "high", team: nil },
        apprentice: llm, person: 7)).to be_nil

      expect(sole(agent.outcomes)).to eq(Squishling::OuterLoopAgent::Outcome.new(
        request_id: "ticket-1.2", call_id: nil, chosen: { "priority" => "high", "team" => nil },
        apprentice: { "priority" => "low", "team" => nil }, person: "7"
      ))
    end

    it "sends a typed result and the same Hash as the same data" do
      typed = klass.call(text: "down")

      Squishling.record_outcome(request_id: "a.1", chosen: typed)
      Squishling.record_outcome(request_id: "a.1", chosen: typed.to_h)

      expect(agent.outcomes.map(&:chosen).uniq).to eq([{ "priority" => "high", "team" => nil }])
    end

    it "leaves the apprentice's result and the person out when they weren't given" do
      Squishling.record_outcome(request_id: "a.1", chosen: { priority: "low" })

      expect(sole(agent.outcomes)).to have_attributes(apprentice: nil, person: nil)
    end

    ["", "a\xFF.1", " a.1", "a.1\n", "a​.1", "a" * 256, 5, :sym].each do |bad|
      it "refuses the request id #{bad.inspect[0, 20]}" do
        expect { Squishling.record_outcome(request_id: bad, chosen: { priority: "low" }) }
          .to raise_error(Squishling::ConfigurationError, /record_outcome request_id: needs a String of 1-255/)
        expect(agent.outcomes).to be_empty
      end
    end

    it "reports against the call as a whole when given its call id, with no request id" do
      Squishling.record_outcome(call_id: "ticket-123", chosen: { priority: "low" })

      expect(sole(agent.outcomes)).to have_attributes(call_id: "ticket-123", request_id: nil,
        chosen: { "priority" => "low" })
    end

    it "takes a call id that ties a with_call_id block to its outcome" do
      Squishling.with_call_id("ticket-9") { klass.call(text: "ok") }

      Squishling.record_outcome(call_id: "ticket-9", chosen: { priority: "low" })

      expect(sole(agent.outcomes).call_id).to eq("ticket-9")
    end

    ["", " a", "a\n", "a\u200Bb", "a" * 251, 5, :sym].each do |bad|
      it "refuses the call id #{bad.inspect[0, 20]}" do
        expect { Squishling.record_outcome(call_id: bad, chosen: { priority: "low" }) }
          .to raise_error(Squishling::ConfigurationError, /record_outcome call_id: needs a String of 1-250/)
        expect(agent.outcomes).to be_empty
      end
    end

    it "needs exactly one of the request id and the call id" do
      [{}, { request_id: "a.1", call_id: "a" }].each do |ids|
        expect { Squishling.record_outcome(chosen: { priority: "low" }, **ids) }
          .to raise_error(Squishling::ConfigurationError, /exactly one of request_id: .* or call_id:/)
      end
      expect(agent.outcomes).to be_empty
    end

    it "takes a request id in another encoding, as UTF-8" do
      Squishling.record_outcome(request_id: "a.1".encode(Encoding::UTF_16LE), chosen: { priority: "low" })

      expect(sole(agent.outcomes).request_id.encoding).to eq(Encoding::UTF_8)
    end

    it "takes a request id up to Coolhand's limit" do
      Squishling.record_outcome(request_id: "a" * 255, chosen: { priority: "low" })

      expect(agent.outcomes.size).to eq(1)
    end

    it "refuses a nil chosen, which would read as no answer instead of 'none of them'" do
      expect { Squishling.record_outcome(request_id: "a.1", chosen: nil) }
        .to raise_error(Squishling::ConfigurationError, /not nil/)
    end

    it "treats a blank person as none" do
      Squishling.record_outcome(request_id: "a.1", chosen: { priority: "low" }, person: "  ")

      expect(sole(agent.outcomes).person).to be_nil
    end

    it "refuses an answer JSON can't hold, naming the argument and not the value" do
      expect { Squishling.record_outcome(request_id: "a.1", chosen: { priority: Float::NAN }) }
        .to raise_error(Squishling::ConfigurationError, /chosen: can't be written as JSON/)
      expect { Squishling.record_outcome(request_id: "a.1", chosen: { priority: "x" }, apprentice: { p: "\xFF" }) }
        .to raise_error(Squishling::ConfigurationError, /apprentice: can't be written as JSON/)
    end

    it "refuses a person that isn't a String or an Integer" do
      expect { Squishling.record_outcome(request_id: "a.1", chosen: { priority: "low" }, person: Object.new) }
        .to raise_error(Squishling::ConfigurationError, /person: must be a String or Integer/)
    end

    it "refuses a person that is not text a client id can hold, without echoing it" do
      ["\xFF", "a\nb", "zero\u200Bwidth", "x" * 251].each do |person|
        expect { Squishling.record_outcome(request_id: "a.1", chosen: { priority: "low" }, person:) }
          .to raise_error(Squishling::ConfigurationError, /person: must be valid text of at most 250 characters/)
      end
    end
  end

  describe "without an outer-loop agent that takes outcomes" do
    it "does nothing when the outer-loop agent is off" do
      Squishling.configure { |config| config.outer_loop_agent = false }

      expect(Squishling.record_outcome(request_id: "a.1", chosen: { priority: "low" })).to be_nil
    end

    it "does nothing for an agent with no outcome method" do
      plain = Object.new.tap { |object| object.define_singleton_method(:around) { |_call, &block| block.call } }
      Squishling.configure { |config| config.outer_loop_agent = plain }

      expect(Squishling.record_outcome(request_id: "a.1", chosen: { priority: "low" })).to be_nil
    end

    it "does nothing when Coolhand isn't loaded" do
      expect(Squishling.record_outcome(request_id: "a.1", chosen: { priority: "low" })).to be_nil
    end
  end

  describe "with Squishling::Testing" do
    before { Squishling.configure { |config| config.outer_loop_agent = agent } }

    it "reports a person's choice against the request the apprentice's report named, after a retry" do
      fake_squishling do |script|
        # The first reply fails the schema, so the accepted request is the second.
        script.apprentice.reply({ priority: 1 }, { priority: "low", team: nil })
      end
      capture = with_apprentice { klass.call(text: "site down") }
      report = sole(capture.reports)

      expect(report.metadata[:request_id]).to end_with(".2")
      Squishling.record_outcome(request_id: report.metadata[:request_id], chosen: report.ruby, apprentice: report.llm)

      expect(sole(agent.outcomes)).to have_attributes(
        request_id: report.metadata[:request_id],
        chosen: { "priority" => "high", "team" => nil },
        apprentice: { "priority" => "low", "team" => nil }
      )
    end

    it "is passed on by the outer-loop agent Testing installs, whichever id names the call" do
      fake_squishling { |script| script.apprentice.reply(priority: "low", team: nil) }
      with_apprentice { klass.call(text: "site down") }

      Squishling.record_outcome(request_id: "a.1", chosen: { priority: "high", team: nil })
      Squishling.record_outcome(call_id: "ticket-123", chosen: { priority: "high", team: nil })

      expect(agent.outcomes).to match(
        [
          have_attributes(request_id: "a.1", call_id: nil, chosen: { "priority" => "high", "team" => nil }),
          have_attributes(request_id: nil, call_id: "ticket-123", chosen: { "priority" => "high", "team" => nil })
        ]
      )
    end
  end
end
