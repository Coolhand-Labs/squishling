# frozen_string_literal: true

require "logger"
require "squishling/testing"
require "stringio"

RSpec.describe Squishling::CodeFence do
  include Squishling::Testing::RSpec

  let(:json) { '{"label": "ok"}' }
  let(:fenced) { "```json\n#{json}\n```" }
  let(:calls) { [] }
  let(:log) { StringIO.new }
  let(:klass) do
    Class.new do
      include Squishling

      squishling escalation: [{ model: "first", attempts: 1 }, { model: "second", attempts: 1 }]
      purpose "Classify."
      output_schema { string :label }

      def self.to_s = "Classifier"
    end
  end

  describe ".unwrap" do
    it "takes exactly one fenced block, with or without the json tag and around it" do
      [fenced, "```\n#{json}\n```", "  \n#{fenced}\n\n", "```json  \r\n#{json}\r\n```",
       "```json\n#{json}\n  ```"].each do |text|
        expect(described_class.unwrap(text)).to eq(json)
      end
    end

    it "keeps backticks inside the JSON" do
      body = '{"label": "a ``` b"}'

      expect(described_class.unwrap("```json\n#{body}\n```")).to eq(body)
    end

    it "takes nothing else" do
      ["Here you go:\n#{fenced}", "#{fenced}\nHope that helps.", "```python\n#{json}\n```", "```JSON\n#{json}\n```",
       "```json #{json}```", "```json\n#{json}", "#{json}\n```", json, "", "~~~\n#{json}\n~~~",
       "#{fenced}\n#{fenced}x"].each do |text|
        expect(described_class.unwrap(text)).to be_nil, text.inspect
      end
    end
  end

  describe "by default" do
    it "makes a fenced reply invalid output, retried and escalated like any other" do
      chats = stub_llm(fenced, { "label" => "bare" })

      expect(klass.call(text: "x").label).to eq("bare")
      expect(chats.size).to eq(2)
      expect(chats.last.messages.last).to include("response was not valid JSON (at line 1 column 1)")
    end

    it "raises InvalidOutputError when every attempt is fenced, keeping the reply as raw" do
      stub_llm(fenced, fenced)

      expect { klass.call(text: "x") }.to raise_error(Squishling::InvalidOutputError) do |error|
        expect(error.errors).to eq(["response was not valid JSON (at line 1 column 1)"])
        expect(error.raw).to eq(fenced)
      end
    end

    it "is off in a fresh configuration" do
      expect(Squishling.config.default_code_fence).to be(false)
    end
  end

  describe "when on" do
    before { klass.squishling(code_fence: true) }

    it "accepts the fenced reply as the result" do
      stub_llm(fenced)

      expect(klass.call(text: "x").label).to eq("ok")
    end

    it "accepts a reply that is not fenced too" do
      stub_llm(json)

      expect(klass.call(text: "x").label).to eq("ok")
    end

    it "still rejects a fence with other text around it" do
      ["Here you go:\n#{fenced}", "#{fenced}\nHope that helps.", "```python\n#{json}\n```",
       "#{fenced}\n#{fenced}"].each do |reply|
        stub_llm(reply, reply)

        expect { klass.call(text: "x") }
          .to raise_error(Squishling::InvalidOutputError, /response was not valid JSON/), reply.inspect
      end
    end

    it "still validates what is inside the fence against the schema" do
      stub_llm("```json\n{\"label\": 1}\n```", "```json\n{\"label\": 1}\n```")

      expect { klass.call(text: "x") }.to raise_error(Squishling::InvalidOutputError, /label/)
    end

    it "reads a fence with nothing in it as an empty reply" do
      stub_llm("```json\n\n```", "```json\n\n```")

      expect { klass.call(text: "x") }.to raise_error(Squishling::InvalidOutputError, /response was empty/)
    end

    it "leaves a reply that isn't valid text to the encoding check" do
      stub_llm((+"```json\n\xFF\n```").force_encoding("UTF-8"), (+"```json\n\xFF\n```").force_encoding("UTF-8"))

      expect { klass.call(text: "x") }.to raise_error(Squishling::InvalidOutputError, /can't represent/)
    end
  end

  describe "layering" do
    def accepts?
      stub_llm(fenced, fenced)
      klass.call(text: "x")
      true
    rescue Squishling::InvalidOutputError
      false
    end

    it "takes config.default_code_fence" do
      Squishling.configure { |c| c.default_code_fence = true }

      expect(accepts?).to be(true)
    end

    it "takes the class over the config, and false turns an inherited true off" do
      Squishling.configure { |c| c.default_code_fence = true }
      klass.squishling(code_fence: false)

      expect(accepts?).to be(false)
    end

    it "is inherited by subclasses, which can turn it off" do
      klass.squishling(code_fence: true)
      child = Class.new(klass)
      off = Class.new(klass) { squishling code_fence: false }

      stub_llm(fenced)
      expect(child.call(text: "x").label).to eq("ok")
      stub_llm(fenced, fenced)
      expect { off.call(text: "x") }.to raise_error(Squishling::InvalidOutputError)
    end

    it "takes the method over the class, both ways" do
      klass.squishling(code_fence: true)
      klass.squish(:other, code_fence: false) { string :label }

      stub_llm(fenced, fenced)
      expect { klass.new.other(text: "x") }.to raise_error(Squishling::InvalidOutputError)
      stub_llm(fenced)
      expect(klass.new.call(text: "x").label).to eq("ok")
    end

    it "takes the method's code_fence over a class that leaves it off" do
      klass.squishling(code_fence: false)
      klass.squish(:fenced, code_fence: true) { string :label }

      stub_llm(fenced)
      expect(klass.new.fenced(text: "x").label).to eq("ok")
    end

    it "takes a step's true over a class and method that say false" do
      klass.squishling(code_fence: false)
      klass.squish(:fenced, code_fence: false, escalation: [{ model: "local", code_fence: true }]) { string :label }

      stub_llm(fenced)
      expect(klass.new.fenced(text: "x").label).to eq("ok")
    end

    it "takes the code_fence of a squish! call's own escalation steps" do
      klass.define_method(:call) do |text:|
        squish!(escalation: [{ model: "local", code_fence: true }], context: { text: })
      end

      stub_llm(fenced)
      expect(klass.new.call(text: "x").label).to eq("ok")
    end

    it "takes the code_fence of a harness step given as a Hash" do
      Squishling.register_harness(:hash_step) do
        define_method(:call) { |run, **| run.escalate({ model: "local", code_fence: true }) }
      end
      klass.squishling(harness: :hash_step)

      stub_llm(fenced)
      expect(klass.call(text: "x").label).to eq("ok")
    end

    describe "for a chat judge" do
      let(:fenced_verdict) { "```json\n#{JSON.generate('verdict' => 'a', 'reason' => 'closer')}\n```" }

      def judged(judge)
        klass.squishling(escalation: ["test-model"], harness: { type: :judged_squishsum, judge: })
        fake_squishling do |llm|
          llm.sample("a").reply({ label: "one" })
          llm.sample("b").reply({ label: "two" })
          llm.judge.reply(fenced_verdict)
        end
      end

      it "rejects a fenced verdict by default" do
        judged({ model: "judge" })

        expect { klass.call(text: "x") }.to raise_error(Squishling::InvalidOutputError, /not valid JSON/)
      end

      it "takes one when the judge's step says so" do
        judged({ model: "judge", code_fence: true })

        expect(klass.call(text: "x").label).to eq("one")
      end

      it "takes one when the method says so" do
        klass.squishling(code_fence: true)
        judged({ model: "judge" })

        expect(klass.call(text: "x").label).to eq("one")
      end
    end

    it "takes the step over the method, class and config, so one model can be trusted less than another" do
      klass.squishling(escalation: [{ model: "local", code_fence: true }, { model: "hosted" }])

      chats = stub_llm(fenced)
      expect(klass.call(text: "x").label).to eq("ok")
      expect(chats.size).to eq(1)
    end

    it "lets a step turn an accepted fence off for itself, moving on to the next step" do
      Squishling.config.default_code_fence = true
      klass.squishling(escalation: [{ model: "strict", code_fence: false }, { model: "lenient" }])

      chats = stub_llm(fenced, fenced)
      expect(klass.call(text: "x").label).to eq("ok")
      expect(chats.size).to eq(2)
      expect(chats.last.messages.last).to include("response was not valid JSON")
    end

    it "reaches a squish! call through the declared level" do
      klass.squishling(code_fence: true)
      klass.define_method(:call) { |text:| squish!(context: { text: }) }

      stub_llm(fenced)
      expect(klass.new.call(text: "x").label).to eq("ok")
    end
  end

  describe "when it is used" do
    let(:logger) { Logger.new(log, level: Logger::DEBUG) }

    before do
      Squishling.config.logger = logger
      klass.squishling(code_fence: true, squawk: ->(**payload) { calls << payload }, squawk_on: :all)
    end

    it "logs a debug line that names the model and none of the reply" do
      stub_llm(fenced.sub("ok", "SECRET_TOKEN"))

      klass.call(text: "x")

      expect(log.string).to match(/DEBUG.*Classifier#call first replied in a code fence/)
      expect(log.string).not_to include("SECRET_TOKEN")
    end

    it "flags the attempt in squawk's metadata" do
      stub_llm(fenced)

      klass.call(text: "x")

      expect(calls.map { |call| call[:metadata][:code_fence] }).to eq([true])
    end

    it "flags a fenced reply that was then rejected for another reason" do
      stub_llm("```json\n{\"label\": 1}\n```", json)

      klass.call(text: "x")

      expect(calls.map { |call| [call[:metadata][:code_fence], call[:error].class] })
        .to eq([[true, Squishling::InvalidOutputError], [false, NilClass]])
    end

    it "never logs or flags a fence it did not accept" do
      klass.squishling(code_fence: false)
      stub_llm(fenced, json)

      klass.call(text: "x")

      expect(log.string).not_to include("code fence")
      expect(calls.map { |call| call[:metadata][:code_fence] }).to eq([false, false])
    end

    it "flags a sample's reply under a harness" do
      klass.squishling(harness: :squishsum, model: "first")
      fake_squishling do |llm|
        llm.sample("a").reply(fenced)
        llm.sample("b").reply(json)
      end

      klass.call(text: "x")

      expect(calls.to_h do |call|
        [call[:metadata][:sample], call[:metadata][:code_fence]]
      end).to eq("a" => true, "b" => false)
    end

    it "sends an outer-loop agent's report the same flag" do
      reports = []
      agent = Object.new
      agent.define_singleton_method(:around) { |_call, &request| request.call }
      agent.define_singleton_method(:report) { |output:, metadata:, error:| reports << [output, metadata, error] }
      Squishling.config.outer_loop_agent = agent
      stub_llm(fenced)

      klass.call(text: "x")

      expect(reports.map { |_, metadata, _| metadata[:code_fence] }).to eq([true])
    end
  end

  describe "in the test helpers" do
    it "validates a fenced reply the way a call does" do
      expect(Squishling::Testing.validate(klass, fenced)).to eq(["response was not valid JSON (at line 1 column 1)"])

      klass.squishling(code_fence: true)

      expect(Squishling::Testing.validate(klass, fenced)).to eq([])
    end

    it "plays a scripted fenced reply through the same check" do
      fake_squishling { |llm| llm.step(:any).reply(fenced) }

      expect { klass.call(text: "x") }.to raise_error(Squishling::InvalidOutputError, /not valid JSON/)

      klass.squishling(code_fence: true)

      expect(klass.call(text: "x").label).to eq("ok")
    end

    it "validates without running include_when:, which is the developer's own code" do
      klass.squishling(escalation: [{ model: "local", code_fence: true, include_when: ->(**) { raise "ran" } }])

      expect(Squishling::Testing.validate(klass, fenced)).to eq([])
    end

    it "validates a reply as the call's first step would" do
      klass.squishling(escalation: [{ model: "local", code_fence: true }])

      expect(Squishling::Testing.validate(klass, fenced)).to eq([])
    end

    it "shows the step's setting in a preview" do
      klass.squishling(escalation: [{ model: "local", code_fence: true }])

      expect(Squishling::Testing.preview(klass)[:step].code_fence).to be(true)
    end
  end

  describe "declaring it" do
    it "refuses anything but true or false, naming the declaration" do
      expect { klass.squishling(code_fence: :json) }
        .to raise_error(Squishling::ConfigurationError, /Classifier code_fence: must be true or false, got :json/)
      expect { klass.squish(:other, code_fence: "yes") { string :label } }
        .to raise_error(Squishling::ConfigurationError, /Classifier squish code_fence: must be true or false/)
      expect { klass.squishling(escalation: [{ model: "m", code_fence: 1 }]) }
        .to raise_error(Squishling::ConfigurationError, /Classifier escalation \(m\) code_fence: must be true or false/)
      expect { Squishling.configure { |c| c.default_code_fence = nil } }
        .to raise_error(Squishling::ConfigurationError, /default_code_fence must be true or false/)
    end

    it "takes nil at a level as no opinion" do
      klass.squishling(code_fence: nil, escalation: [{ model: "m", code_fence: nil }])

      stub_llm(fenced, fenced)
      expect { klass.call(text: "x") }.to raise_error(Squishling::InvalidOutputError)
    end

    it "passes Squishling.verify" do
      klass.squishling(code_fence: true, escalation: [{ model: "m", code_fence: false }])

      expect(Squishling.verify(klass).problems).to be_empty
    end

    it "changes an apprentice's fingerprint only when it is turned on" do
      off = klass.squishling_definition(:call).send(:apprentice_fingerprint)
      klass.squishling(code_fence: false)
      expect(klass.squishling_definition(:call).send(:apprentice_fingerprint)).to eq(off)
      klass.squishling(code_fence: true)
      expect(klass.squishling_definition(:call).send(:apprentice_fingerprint)).not_to eq(off)
    end
  end
end
