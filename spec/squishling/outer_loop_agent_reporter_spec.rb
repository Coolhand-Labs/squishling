# frozen_string_literal: true

require "squishling/testing"

# An outer-loop agent that defines report(output:, metadata:, error:) is sent the reports squawk produces, and one that
# doesn't is never sent output.
RSpec.describe Squishling::OuterLoopAgent, ".reporter" do
  include Squishling::Testing::RSpec

  let(:klass) do
    Class.new do
      include Squishling

      squishling escalation: [{ model: "claude-haiku-4-5", attempts: 2 }, "claude-sonnet-5-5"]
      purpose "Classify."
      output_schema { string :label }

      def self.to_s = "Classifier"
    end
  end
  let(:ok) { { "label" => "ok" } }
  let(:bad) { { "label" => 1 } }
  let(:reports) { [] }

  # An outer-loop agent whose report takes the given block (default: record each report in reports).
  def reporting_agent(&report)
    log = reports
    report ||= ->(output:, metadata:, error:) { log << { output:, metadata:, error: } }
    Object.new.tap do |agent|
      agent.define_singleton_method(:around) { |_call, &block| block.call }
      agent.define_singleton_method(:report, &report)
    end
  end

  def install(agent) = Squishling.configure { |c| c.outer_loop_agent = agent }

  def squawked
    @squawked ||= []
  end

  describe "an agent that doesn't define report" do
    it "is sent nothing, and the call is unchanged, even with a squawk hook set" do
      calls = []
      agent = Object.new
      agent.define_singleton_method(:around) { |call, &block| block.call.tap { calls << call } }
      install(agent)
      Squishling.configure { |c| c.squawk = ->(**payload) { squawked << payload } }
      stub_llm(bad, ok)

      expect(klass.call(text: "x").label).to eq("ok")
      expect(calls.size).to eq(2)
      expect(squawked.size).to eq(2)
      expect(Squishling::OuterLoopAgent.reporter).to be_nil
    end
  end

  describe "an agent that defines report" do
    before { install(reporting_agent) }

    it "is sent each attempt's output, error, and the squawk metadata, with no squawk hook configured" do
      stub_llm(bad, ok)

      klass.call(text: "x")

      expect(reports.map { |r| r[:output] }).to eq([bad, ok])
      expect(reports.map { |r| r[:error].class }).to eq([Squishling::InvalidOutputError, NilClass])
      expect(reports.map { |r| r[:metadata].values_at(:attempt, :attempts, :final, :model, :role, :stopped) })
        .to eq([[1, 3, false, "claude-haiku-4-5", nil, nil], [2, 3, false, "claude-haiku-4-5", nil, nil]])
      expect(reports.map { |r| r[:metadata][:call_id] }.uniq.size).to eq(1)
      expect(reports.first[:metadata]).to include(label: "Classifier#call", apprentice: false, repeated: false)
    end

    it "gets exactly what the squawk hook gets" do
      Squishling.configure { |c| c.squawk = ->(**payload) { squawked << payload } }
      stub_llm(bad, ok)

      klass.call(text: "x")

      expect(reports).to eq(squawked)
    end

    it "names a sample's role and name" do
      klass.squishling(harness: :squishsum, escalation: [{ model: "test-model", attempts: 1 }])
      stub_llm_chats([ok], [ok])

      klass.call(text: "x")

      expect(reports.map { |r| r[:metadata].values_at(:role, :sample) })
        .to contain_exactly([:sample, "a"], [:sample, "b"])
    end

    it "marks an attempt that repeated a rejected reply" do
      klass.squishling(escalation: [{ model: "test-model", attempts: 3 }, "other-model"])
      stub_llm(bad, bad, ok)

      klass.call(text: "x")

      expect(reports.map { |r| r[:metadata].values_at(:attempt, :final, :repeated) })
        .to eq([[1, false, false], [2, false, true], [4, true, false]])
    end

    it "is narrowed by squawk_on:, like the squawk hook" do
      klass.squishling(squawk_on: :rejections)
      stub_llm(bad, ok)

      klass.call(text: "x")

      expect(reports.map { |r| r[:error].class }).to eq([Squishling::InvalidOutputError])
    end

    it "is sent nothing for squawk: false on the method, though the class's other methods still report" do
      klass.class_eval do
        squish(:quiet, squawk: false) { string :label }
        squish(:loud) { string :label }
        def quiet(text:) = raise(NotImplementedError)
        def loud(text:) = raise(NotImplementedError)
      end
      stub_llm(ok, ok)

      klass.new.quiet(text: "x")
      expect(reports).to be_empty

      klass.new.loud(text: "x")
      expect(reports.size).to eq(1)
    end

    it "is sent nothing for squawk: false on the class" do
      klass.squishling(squawk: false)
      stub_llm(ok)

      klass.call(text: "x")

      expect(reports).to be_empty
    end

    it "is sent nothing for squawk = false in the configuration, unless a class sets its own hook" do
      Squishling.configure { |c| c.squawk = false }
      stub_llm(ok, ok)

      klass.call(text: "x")
      expect(reports).to be_empty

      klass.squishling(squawk: ->(**) {})
      klass.call(text: "y")
      expect(reports.size).to eq(1)
    end

    it "is sent a report after the squawk hook's" do
      order = []
      klass.squishling(squawk: ->(**) { order << :hook })
      install(reporting_agent { |**| order << :agent })
      stub_llm(ok)

      klass.call(text: "x")

      expect(order).to eq(%i[hook agent])
    end

    it "is called on the thread that makes the report: the caller's, for samples too" do
      threads = []
      install(reporting_agent { |**| threads << Thread.current })
      klass.squishling(harness: :squishsum, escalation: [{ model: "test-model", attempts: 1 }])
      stub_llm_chats([ok], [ok])

      klass.call(text: "x")

      expect(threads).to eq([Thread.current, Thread.current])
    end

    it "is told of an apprentice's shadow run, with apprentice: true" do
      klass.squishling(model: "test-model", apprentice_mode: { report: ->(**) {} })
      klass.class_eval { def call(text:) = { label: text } }
      stub_llm(ok)

      klass.call(text: "ok")

      expect(reports.map { |r| r[:metadata][:apprentice] }).to eq([true])
    end

    it "lets its own exceptions propagate unwrapped" do
      boom = Class.new(StandardError)
      install(reporting_agent { |**| raise boom, "report broke" })
      stub_llm(ok)

      expect { klass.call(text: "x") }.to raise_error(boom, "report broke")
    end

    it "is narrowed by a list, and sent a squish! call's reports" do
      klass.squishling(squawk_on: %i[rejections final])
      klass.define_method(:call) { |text:| squish! if text }
      stub_llm(bad, ok)

      klass.call(text: "x")

      expect(reports.map { |r| r[:error].class }).to eq([Squishling::InvalidOutputError])
    end

    it "takes only the keywords it declares" do
      errors = []
      install(reporting_agent { |error: nil| errors << error })
      stub_llm(bad, ok)

      klass.call(text: "x")

      expect(errors.map(&:class)).to eq([Squishling::InvalidOutputError, NilClass])
    end
  end

  describe "a stopped call" do
    let(:big) { FakeChat::Response.new(bad, nil, { input_tokens: 100, output_tokens: 10_000 }) }

    before do
      install(reporting_agent)
      klass.squishling(
        escalation: [{ model: "claude-haiku-4-5", attempts: 2 }, { model: "claude-sonnet-5-5", attempts: 2 }],
        max_total_output_tokens: 25_000, squawk_on: :final
      )
      stub_llm(big, big, big, big)
    end

    it "is reported once, with the error and no output, and the same report goes to squawk" do
      Squishling.configure { |c| c.squawk = ->(**payload) { squawked << payload } }

      expect { klass.call(text: "x") }.to raise_error(Squishling::BudgetExhaustedError)

      expect(reports.size).to eq(1)
      expect(reports.first).to include(output: nil, error: an_instance_of(Squishling::BudgetExhaustedError))
      expect(reports.first[:metadata]).to include(stopped: :budget, final: true)
      expect(reports).to eq(squawked)
    end

    it "is reported before squish_fallback takes over" do
      order = []
      install(reporting_agent { |metadata:, **| order << [:report, metadata[:stopped]] })
      klass.squish_fallback do |error, **|
        order << [:fallback, error.class]
        { label: "fallback" }
      end

      expect(klass.call(text: "x").label).to eq("fallback")
      expect(order).to eq([%i[report budget], [:fallback, Squishling::BudgetExhaustedError]])
    end

    it "is reported once when the error passes through an outer squished call" do
      inner = klass
      outer = Class.new do
        include Squishling

        squishling escalation: ["claude-haiku-4-5"]
        purpose "Outer."
        output_schema { string :label }
        define_method(:call) { |text:| inner.call(text:) }
      end

      expect { outer.call(text: "x") }.to raise_error(Squishling::BudgetExhaustedError)
      expect(reports.count { |r| r[:metadata][:stopped] }).to eq(1)
    end
  end

  describe "the Coolhand agent" do
    it "defines no report, so no output reaches it" do
      expect(Squishling::OuterLoopAgents::Coolhand.method_defined?(:report)).to be(false)
    end
  end

  describe "configuring" do
    it "rejects a report that takes positional arguments, at setup" do
      agent = reporting_agent { |output, metadata, error| [output, metadata, error] }

      expect { install(agent) }
        .to raise_error(Squishling::ConfigurationError, /outer-loop agent's report is called with keywords/)
    end

    it "rejects a report that requires an unknown keyword, at setup" do
      agent = reporting_agent { |output:, extra:| [output, extra] }

      expect { install(agent) }
        .to raise_error(Squishling::ConfigurationError, /requires unknown keyword\(s\) extra/)
    end

    it "accepts a report that takes **" do
      expect { install(reporting_agent { |**_report| nil }) }.not_to raise_error
    end
  end

  describe "with the Squishling::Testing helpers" do
    it "keeps capture_squawk working beside an agent that reports" do
      install(reporting_agent)
      stub_llm(ok)

      capture = with_squawk { klass.call(text: "x") }

      expect(capture.calls.size).to eq(1)
      expect(reports.size).to eq(1)
    end

    it "slices a narrow report's keywords once Testing is installed" do
      errors = []
      install(reporting_agent { |error: nil| errors << error })
      fake_squishling { |llm| llm.step(:any).reply(bad, ok) }

      klass.call(text: "x")

      expect(errors.map(&:class)).to eq([Squishling::InvalidOutputError, NilClass])
    end

    it "sends no report, and builds none, when the app agent has no report" do
      agent = Object.new
      agent.define_singleton_method(:around) { |_call, &block| block.call }
      install(agent)
      fake_squishling { |llm| llm.step(:any).reply(ok) }

      expect(Squishling::OuterLoopAgent.reporter).to be_nil
    end

    it "still sends the app agent's reports once Testing is installed, and none when it has no report" do
      install(reporting_agent)
      fake_squishling { |llm| llm.step(:any).reply(bad, ok) }

      klass.call(text: "x")
      expect(reports.map { |r| r[:output] }).to eq([bad, ok])

      reports.clear
      agent = Object.new
      agent.define_singleton_method(:around) { |_call, &block| block.call }
      install(agent)
      fake_squishling { |llm| llm.step(:any).reply(ok) }

      expect { klass.call(text: "x") }.not_to raise_error
      expect(reports).to be_empty
    end
  end
end
