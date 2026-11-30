# frozen_string_literal: true

require "logger"
require "squishling/testing"
require "stringio"

RSpec.describe "Squishling squawk" do
  let(:calls) { [] }
  let(:recorder) { ->(**payload) { calls << payload } }
  let(:klass) do
    Class.new do
      include Squishling

      squishling escalation: [{ model: "test-model", attempts: 2 }]
      purpose "Classify."
      output_schema { string :label }

      def initialize
        @secret = "SECRET_IVAR"
      end
    end
  end

  describe "by default" do
    it "does nothing and leaves the call unchanged" do
      stub_llm({ "label" => "ok" })

      expect(klass.call(text: "x").label).to eq("ok")
    end
  end

  describe "when a sample fails in its last round" do
    include Squishling::Testing::RSpec

    before { klass.squishling(harness: :squishsum, model: "test-model", squawk: recorder) }

    it "reports an accepted sibling before raising a terminal rejection" do
      klass.squishling(squawk_on: :all)
      fake_squishling do |llm|
        llm.sample("a").reply(label: 1).once
        llm.sample("b").reply(label: "ok").once
      end

      expect { klass.call(text: "x") }.to raise_error(Squishling::InvalidOutputError) do |error|
        expect(calls.map { |call| call[:metadata][:sample] }).to eq(%w[a b])
        expect(calls.map { |call| call[:error] }).to eq([error, nil])
      end
    end

    it "reports both rejections to squawk and the outer-loop agent, then raises the first" do
      rejections = []
      agent = Object.new
      agent.define_singleton_method(:around) { |_call, &request| request.call }
      agent.define_singleton_method(:invalid_output) { |rejection| rejections << rejection }
      Squishling.config.outer_loop_agent = agent
      klass.squishling(squawk_on: :rejections)
      fake_squishling do |llm|
        llm.sample("a").reply(label: 1).once
        llm.sample("b").reply(label: 2).once
      end

      expect { klass.call(text: "x") }.to raise_error(Squishling::InvalidOutputError) do |error|
        expect(calls.map { |call| call[:metadata][:sample] }).to eq(%w[a b])
        expect(calls.first[:error]).to be(error)
        expect(rejections.map(&:sample)).to eq(%w[a b])
      end
    end

    it "reports an accepted sibling before raising a terminal LLM error" do
      klass.squishling(squawk_on: :all)
      error = Squishling::LLMError.new("request timed out")
      fake_squishling do |llm|
        llm.sample("a").reply(error).once
        llm.sample("b").reply(label: "ok").once
      end

      expect { klass.call(text: "x") }.to raise_error(Squishling::LLMError) { |raised| expect(raised).to be(error) }
      expect(calls.map { |call| call[:metadata][:sample] }).to eq(%w[a b])
    end

    it "reports the sibling of a sample that repeats its rejected reply, then raises that rejection" do
      klass.squishling(model: nil, escalation: [{ model: "slow", attempts: 3 }], squawk_on: :all)
      fake_squishling do |llm|
        llm.sample("a").reply({ label: 1 }, { label: 1 })
        llm.sample("b").reply({ label: 2 }, { label: "ok" })
      end

      expect { klass.call(text: "x") }.to raise_error(Squishling::InvalidOutputError) do |error|
        expect(calls.map { |call| call[:metadata].values_at(:sample, :attempt, :repeated) })
          .to eq([["a", 1, false], ["b", 1, false], ["a", 2, true], ["b", 2, false]])
        expect(calls[2][:error]).to be(error)
      end
    end

    it "raises a setup error before recording any sample of the round" do
      klass.squishling(squawk_on: :all)
      fake_squishling do |llm|
        llm.sample("a").reply(Squishling::ConfigurationError.new("bad key")).once
        llm.sample("b").reply(label: "ok").once
      end

      expect { klass.call(text: "x") }.to raise_error(Squishling::ConfigurationError)
      expect(calls).to be_empty
    end

    it "raises a later sample's terminal error when an earlier sample could still retry" do
      log = StringIO.new
      Squishling.config.logger = Logger.new(log)
      Squishling.register_harness(:two_stages) { def call(run) = run.samples(run.stages.first(2)).first }
      klass.squishling(escalation: [{ model: "slow", attempts: 3 }, "fast"], harness: :two_stages, squawk_on: :all)
      adapter = fake_squishling do |llm|
        llm.sample("a").reply(label: 1).once
        llm.sample("b").reply(label: 2).once
      end

      expect { klass.call(text: "x") }.to raise_error(Squishling::InvalidOutputError) do |error|
        expect(calls.map { |call| call[:metadata].values_at(:sample, :attempt, :attempts, :final) })
          .to eq([["a", 1, 3, true], ["b", 1, 1, true]])
        expect(calls.last[:error]).to be(error)
      end
      expect(adapter.requests.size).to eq(2)
      expect(log.string).not_to include("retrying")
    end

    describe "whether the call is ending" do
      def final_flags = calls.map { |call| call[:metadata].values_at(:sample, :attempt, :final) }

      before { klass.squishling(model: nil, escalation: [{ model: "slow", attempts: 2 }], squawk_on: :all) }

      it "marks a rejected sample with attempts left final when another sample's repeated reply ends the call" do
        klass.squishling(escalation: [{ model: "slow", attempts: 3 }])
        fake_squishling do |llm|
          llm.sample("a").reply({ label: 1 }, { label: 3 })
          llm.sample("b").reply({ label: 2 }, { label: 2 })
        end

        expect { klass.call(text: "x") }.to raise_error(Squishling::InvalidOutputError) do |error|
          expect(final_flags).to eq([["a", 1, false], ["b", 1, false], ["a", 2, true], ["b", 2, true]])
          expect(calls[2][:metadata]).to include(attempts: 3, repeated: false)
          expect(calls[3][:error]).to be(error)
        end
      end

      it "marks a sample whose request failed with attempts left final when another sample's repeated reply ends it" do
        klass.squishling(escalation: [{ model: "slow", attempts: 3 }])
        timeout = Squishling::LLMError.new("timed out")
        fake_squishling do |llm|
          llm.sample("a").reply(timeout, timeout)
          llm.sample("b").reply({ label: 2 }, { label: 2 })
        end

        expect { klass.call(text: "x") }.to raise_error(Squishling::InvalidOutputError)
        expect(final_flags).to eq([["a", 1, false], ["b", 1, false], ["a", 2, true], ["b", 2, true]])
        expect(calls[2][:error]).to be(timeout)
      end

      it "marks a sample with attempts left final when another sample's failed last request ends the call" do
        Squishling.register_harness(:two_stages) { def call(run) = run.samples(run.stages.first(2)).first }
        klass.squishling(escalation: [{ model: "slow", attempts: 3 }, "fast"], harness: :two_stages)
        timeout = Squishling::LLMError.new("timed out")
        fake_squishling do |llm|
          llm.sample("a").reply({ label: 1 }).once
          llm.sample("b").reply(timeout).once
        end

        expect { klass.call(text: "x") }.to raise_error(Squishling::LLMError)
        expect(calls.map { |call| call[:metadata].values_at(:sample, :attempt, :attempts, :final) })
          .to eq([["a", 1, 3, true], ["b", 1, 1, true]])
      end

      it "keeps final: false for every sample of a round that doesn't end the call" do
        fake_squishling do |llm|
          llm.sample("a").reply({ label: 1 }, { label: "ok" })
          llm.sample("b").reply(Squishling::LLMError.new("timed out"), { label: "ok" })
        end

        expect(klass.call(text: "x").label).to eq("ok")
        expect(final_flags).to eq([["a", 1, false], ["b", 1, false], ["a", 2, true], ["b", 2, true]])
      end

      it "leaves an accepted sibling's final: to its own attempt" do
        klass.squishling(escalation: [{ model: "slow", attempts: 3 }])
        fake_squishling do |llm|
          llm.sample("a").reply({ label: "ok" })
          llm.sample("b").reply({ label: 1 }, { label: 2 }, { label: 3 })
        end

        expect { klass.call(text: "x") }.to raise_error(Squishling::InvalidOutputError)
        expect(final_flags).to eq([["a", 1, false], ["b", 1, false], ["b", 2, false], ["b", 3, true]])
      end

      it "gives squawk_on: :final the report of a sample that was cut off" do
        klass.squishling(escalation: [{ model: "slow", attempts: 3 }], squawk_on: :final)
        fake_squishling do |llm|
          llm.sample("a").reply({ label: 1 }, { label: 3 })
          llm.sample("b").reply({ label: 2 }, { label: 2 })
        end

        expect { klass.call(text: "x") }.to raise_error(Squishling::InvalidOutputError)
        expect(final_flags).to eq([["a", 2, true], ["b", 2, true]])
      end
    end

    it "runs every sample's validator before any report, so a later sample's exception beats an earlier report" do
      klass.squishling(squawk_on: :all)
      fake_squishling do |llm|
        llm.sample("a").reply({ label: "ok" }).once
        llm.sample("b").reply({ label: "boom" }).once
      end
      klass.squish_validate { |result, **| raise "validator bug" if result.label == "boom" }

      expect { klass.call(text: "x") }.to raise_error(RuntimeError, "validator bug")
      expect(calls).to be_empty
    end

    it "doesn't log a retry of the sibling that the failed round will never make" do
      log = StringIO.new
      Squishling.config.logger = Logger.new(log)
      Squishling.register_harness(:two_stages) { def call(run) = run.samples(run.stages.first(2)).first }
      klass.squishling(escalation: ["fast", { model: "slow", attempts: 3 }], harness: :two_stages)
      adapter = fake_squishling do |llm|
        llm.sample("a").reply(label: 1).once
        llm.sample("b").reply(label: 2).once
      end

      expect { klass.call(text: "x") }.to raise_error(Squishling::InvalidOutputError)
      expect(adapter.requests.size).to eq(2)
      expect(calls.map { |call| call[:metadata][:sample] }).to eq(%w[a b])
      expect(log.string).not_to include("retrying")
    end

    it "logs a retry when every sample can go on" do
      log = StringIO.new
      Squishling.config.logger = Logger.new(log)
      klass.squishling(model: nil, escalation: [{ model: "slow", attempts: 2 }])
      fake_squishling do |llm|
        llm.sample("a").reply(Squishling::LLMError.new("timed out"), { label: "ok" })
        llm.sample("b").reply({ label: 2 }, { label: "ok" })
      end

      expect(klass.call(text: "x").label).to eq("ok")
      expect(log.string).to include("sample a attempt 1 of 2 (slow) failed, retrying: timed out")
        .and include("sample b attempt 1 of 2 (slow) failed, retrying: value at `/label`")
    end

    it "reports a failed re-ask with the params it was sent with" do
      klass.squishling(model: nil, escalation: [{ model: "slow", params: { temperature: 0 }, attempts: 2,
                                                  retry_temperature: 1 }])
      fake_squishling do |llm|
        llm.sample("a").reply({ label: 1 }, Squishling::LLMError.new("timed out"))
        llm.sample("b").reply({ label: "ok" })
      end

      expect { klass.call(text: "x") }.to raise_error(Squishling::LLMError)
      expect(calls.last[:metadata]).to include(sample: "a", attempt: 2, final: true, params: { temperature: 1 })
    end

    it "lets the user's own exception about a sibling replace the terminal error, past squish_fallback" do
      fake_squishling do |llm|
        llm.sample("a").reply(Squishling::LLMError.new("timed out")).once
        llm.sample("b").reply({ label: "ok" }).once
      end
      klass.squish_validate { |_result, **| raise "a bug in squish_validate" }
      klass.squish_fallback { |**| { label: "fallback" } }

      expect { klass.call(text: "x") }.to raise_error(RuntimeError, "a bug in squish_validate")
    end

    it "names the request behind the sample it returned, even when its sibling passed in an earlier round" do
      klass.output_schema("type" => "boolean")
      klass.squishling(model: nil, escalation: [{ model: "slow", attempts: 2 }])
      fake_squishling do |llm|
        llm.sample("a").reply("not a boolean", true)
        llm.sample("b").reply(true).once
      end

      accepted = Squishling.with_call_id("agreeing-call") do |handle|
        klass.call(text: "x")
        handle.accepted_request_id
      end
      expect(accepted).to eq("agreeing-call.3")
    end

    it "names the request a sample was accepted from when an adapter reuses its Response in a later round" do
      shared = Squishling::Adapter::Response.new(content: { "label" => "ok" })
      replies = { "a" => [Squishling::Adapter::Response.new(content: { "label" => 1 }), shared], "b" => [shared] }
      agent = Object.new
      agent.define_singleton_method(:around) do |call, &request|
        Thread.current[:sample] = call.sample
        request.call
      end
      Squishling.configure do |config|
        config.outer_loop_agent = agent
        config.adapter = Class.new(Squishling::Adapter::Base) do
          define_method(:complete) { |_request| replies.fetch(Thread.current[:sample]).shift }
        end.new
      end
      Squishling.register_harness(:second_sample) { def call(run) = run.samples([run.stages.first] * 2).last }
      klass.squishling(model: nil, escalation: [{ model: "slow", attempts: 2 }], harness: :second_sample)

      accepted = Squishling.with_call_id("reused-response") do |handle|
        klass.call(text: "x")
        handle.accepted_request_id
      end
      expect(accepted).to eq("reused-response.2")
    end

    # true is one object, so an accepted sibling must not claim the result of a later request.
    describe "when a harness recovers with a boolean result" do
      before do
        Squishling.register_harness(:recovering) do
          def call(run)
            run.samples([run.stages.first] * 2).first
          rescue Squishling::InvalidOutputError
            run.escalate(run.stages.last)
          end
        end
        klass.output_schema("type" => "boolean")
      end

      def accepted_request
        Squishling.with_call_id("recovering-call") do |handle|
          klass.call(text: "x")
          handle.accepted_request_id
        end
      end

      it "names the request that answered, not a sibling accepted in the failed round" do
        klass.squishling(escalation: %w[fast slow], harness: :recovering)
        fake_squishling do |llm|
          llm.sample("a").reply("not a boolean").once
          llm.sample("b").reply(true).once
          llm.step("slow").reply(true)
        end

        expect(accepted_request).to eq("recovering-call.3")
      end

      it "names the request that answered, not a sibling accepted in an earlier round" do
        klass.squishling(escalation: [{ model: "fast", attempts: 2 }, "slow"], harness: :recovering)
        fake_squishling do |llm|
          llm.sample("a").reply(true).once
          llm.sample("b").reply("not a boolean", "still not a boolean")
          llm.step("slow").reply(true)
        end

        expect(accepted_request).to eq("recovering-call.4")
      end
    end
  end

  describe "what the hook receives" do
    before { Squishling.configure { |c| c.squawk = recorder } }

    it "marks the attempt that repeated a rejected reply, and numbers the next step's attempts past the skipped ones" do
      klass.squishling(escalation: [{ model: "test-model", attempts: 3 }, "other-model"])
      bad = { "label" => 1 }
      stub_llm(bad, bad, { "label" => "ok" })
      klass.call(text: "x")

      expect(calls.map { |call| call[:metadata].values_at(:attempt, :final, :repeated) })
        .to eq([[1, false, false], [2, false, true], [4, true, false]])
      expect(calls.map { |call| call[:metadata][:model] }).to eq(%w[test-model test-model other-model])
    end

    it "is final when the repeat leaves no step to move to" do
      bad = { "label" => 1 }
      stub_llm(bad, bad)

      expect { klass.call(text: "x") }.to raise_error(Squishling::InvalidOutputError)
      expect(calls.map { |call| call[:metadata].values_at(:attempt, :final, :repeated) })
        .to eq([[1, false, false], [2, true, true]])
    end

    it "is final on a repeat that skips the step's remaining attempts, though it isn't the last attempt" do
      klass.squishling(escalation: [{ model: "test-model", attempts: 3 }])
      bad = { "label" => 1 }
      stub_llm(bad, bad, { "label" => "ok" })

      expect { klass.call(text: "x") }.to raise_error(Squishling::InvalidOutputError)
      expect(calls.map { |call| call[:metadata].values_at(:attempt, :attempts, :final, :repeated) })
        .to eq([[1, 3, false, false], [2, 3, true, true]])
    end

    it "gets the raw output, no error, and metadata for an accepted attempt" do
      stub_llm({ "label" => "ok" })
      klass.call(text: "x")

      expect(calls.size).to eq(1)
      call = calls.first
      expect(call[:output]).to eq("label" => "ok")
      expect(call[:error]).to be_nil
      expect(call[:metadata]).to include(
        label: "#{klass}#call", attempt: 1, attempts: 2, final: false, model: "test-model", params: {}
      )
      expect(JSON.parse(call[:metadata][:input])).to eq("arguments" => { "text" => "x" })
    end

    it "fires for each attempt, with the rejection as the error" do
      stub_llm({ "label" => 1 }, { "label" => "ok" })
      klass.call(text: "x")

      rejected, accepted = calls
      expect(rejected[:error]).to be_a(Squishling::InvalidOutputError)
      expect(rejected[:error].raw).to eq("label" => 1)
      expect(rejected[:output]).to eq("label" => 1)
      expect(rejected[:metadata]).to include(attempt: 1, final: false)
      expect(accepted[:error]).to be_nil
      expect(accepted[:metadata]).to include(attempt: 2, final: true)
    end

    it "gets the final InvalidOutputError that is raised" do
      stub_llm('{"label": SECRET_TOKEN}', "not json")

      expect { klass.call(text: "x") }.to raise_error(Squishling::InvalidOutputError) do |raised|
        expect(calls.last[:error]).to be(raised)
        expect(calls.last[:output]).to eq("not json")
        expect(calls.first[:output]).to include("SECRET_TOKEN")
        expect(calls.first[:error].models).to eq(["test-model"])
      end
    end

    it "fires for a squish_validate rejection" do
      klass.squish_validate { |_result, **| "nope" }
      stub_llm({ "label" => "a" }, { "label" => "b" })

      expect { klass.call(text: "x") }.to raise_error(Squishling::InvalidOutputError)
      expect(calls.map { |call| call[:error].errors }).to eq([["nope"], ["nope"]])
    end

    it "fires with no output when the provider call fails" do
      error = Squishling::LLMError.new("boom")
      stub_llm(error, error)

      expect { klass.call(text: "x") }.to raise_error(Squishling::LLMError)
      expect(calls.map { |call| call[:output] }).to eq([nil, nil])
      expect(calls.map { |call| call[:error] }).to all(be_a(Squishling::LLMError))
      expect(calls.last[:metadata]).to include(final: true)
    end

    it "doesn't fire for a configuration error" do
      stub_llm(Squishling::ConfigurationError.new("bad key"))

      expect { klass.call(text: "x") }.to raise_error(Squishling::ConfigurationError)
      expect(calls).to be_empty
    end

    it "doesn't send instance variables with the input" do
      stub_llm({ "label" => "ok" })
      klass.call(text: "x")

      expect(calls.first[:metadata][:input]).not_to include("SECRET_IVAR")
    end

    it "includes the response's model and token usage when the adapter reports them" do
      tokens = { input_tokens: 3, output_tokens: 4 }
      stub_llm(FakeChat::Response.new({ "label" => "ok" }, "served-model", tokens))
      klass.call(text: "x")

      expect(calls.first[:metadata]).to include(model: "served-model", usage: { input_tokens: 3, output_tokens: 4 })
    end

    it "includes the finish reason, nil when the adapter reported none" do
      stub_llm(FakeChat::Response.new("", nil, nil, :max_tokens), { "label" => "ok" })
      klass.call(text: "x")

      cut_off, accepted = calls
      expect(cut_off[:metadata]).to include(finish_reason: :max_tokens)
      expect(cut_off[:error]).to have_attributes(truncated?: true)
      expect(accepted[:metadata]).to have_key(:finish_reason)
      expect(accepted[:metadata][:finish_reason]).to be_nil
    end

    it "reports usage as nil when the adapter reported no token counts" do
      stub_llm({ "label" => "ok" })
      klass.call(text: "x")

      expect(calls.first[:metadata]).to have_key(:usage)
      expect(calls.first[:metadata][:usage]).to be_nil
    end

    it "lets an exception raised by the hook propagate unchanged" do
      Squishling.configure { |c| c.squawk = ->(**) { raise ArgumentError, "tracer down" } }
      stub_llm({ "label" => "ok" })

      expect { klass.call(text: "x") }.to raise_error(ArgumentError, "tracer down")
    end
  end

  describe "keywords" do
    it "passes only the keywords the hook declares" do
      seen = []
      Squishling.configure { |c| c.squawk = ->(error:) { seen << error } }
      stub_llm({ "label" => 1 }, { "label" => "ok" })
      klass.call(text: "x")

      expect(seen.map(&:class)).to eq([Squishling::InvalidOutputError, NilClass])
    end

    it "passes everything to a hook that takes **" do
      Squishling.configure { |c| c.squawk = ->(output:, **rest) { calls << [output, rest.keys.sort] } }
      stub_llm({ "label" => "ok" })
      klass.call(text: "x")

      expect(calls).to eq([[{ "label" => "ok" }, %i[error metadata]]])
    end

    it "accepts a zero-argument lambda, a proc, and a Method" do
      seen = calls
      recorder_class = Class.new { define_singleton_method(:record) { |output:| seen << output } }
      [-> { seen << :lambda }, proc { seen << :proc }, recorder_class.method(:record)].each do |hook|
        Squishling.configure { |c| c.squawk = hook }
        stub_llm({ "label" => "ok" })
        klass.call(text: "x")
      end

      expect(calls).to eq([:lambda, :proc, { "label" => "ok" }])
    end

    it "accepts any object that responds to call" do
      seen = calls
      hook = Object.new
      hook.define_singleton_method(:call) { |output:, **| seen << output }
      Squishling.configure { |c| c.squawk = hook }
      stub_llm({ "label" => "ok" })
      klass.call(text: "x")

      expect(calls).to eq([{ "label" => "ok" }])
    end
  end

  describe "precedence" do
    let(:config_calls) { [] }
    let(:class_calls) { [] }
    let(:method_calls) { [] }

    before { Squishling.configure { |c| c.squawk = ->(**) { config_calls << :config } } }

    it "uses the configured hook when the class and method declare none" do
      stub_llm({ "label" => "ok" })
      klass.call(text: "x")

      expect(config_calls).to eq([:config])
    end

    it "prefers the class's hook, and a subclass inherits it" do
      klass.squishling(squawk: ->(**) { class_calls << :class })
      stub_llm({ "label" => "ok" }, { "label" => "ok" })
      klass.call(text: "x")
      Class.new(klass).call(text: "x")

      expect(class_calls).to eq(%i[class class])
      expect(config_calls).to be_empty
    end

    it "prefers the method's hook over the class's" do
      klass.squishling(squawk: ->(**) { class_calls << :class })
      klass.squish(:other, squawk: ->(**) { method_calls << :method }) { string :label }
      klass.define_method(:other) { |text:| raise NotImplementedError, text }
      stub_llm({ "label" => "ok" })
      klass.new.other(text: "x")

      expect(method_calls).to eq([:method])
      expect(class_calls).to be_empty
    end

    it "silences inherited hooks with false" do
      klass.squishling(squawk: false)
      stub_llm({ "label" => "ok" })
      klass.call(text: "x")

      expect(config_calls).to be_empty
    end

    it "lets a subclass silence its parent's hook" do
      klass.squishling(squawk: ->(**) { class_calls << :class })
      subclass = Class.new(klass) { squishling squawk: false }
      stub_llm({ "label" => "ok" })
      subclass.call(text: "x")

      expect(class_calls).to be_empty
      expect(config_calls).to be_empty
    end

    it "carries the hook through squish!" do
      klass.squishling(squawk: ->(**) { class_calls << :class })
      klass.define_method(:call) { |text:| squish! if text }
      stub_llm({ "label" => "ok" })
      klass.call(text: "x")

      expect(class_calls).to eq([:class])
    end
  end

  describe "paths that don't call the LLM" do
    before { Squishling.configure { |c| c.squawk = recorder } }

    it "doesn't fire for a deterministic return" do
      klass.squish_when { |**| false }
      klass.define_method(:call) { |text:| result(label: text) }

      expect(klass.call(text: "x").label).to eq("x")
      expect(calls).to be_empty
    end

    it "fires for the failed attempts before a fallback, but not for the fallback's return" do
      klass.squish_fallback { |_error, **| { label: "fallback" } }
      stub_llm(nil, nil)

      expect(klass.call(text: "x").label).to eq("fallback")
      expect(calls.size).to eq(2)
      expect(calls.map { |call| call[:error] }).to all(be_a(Squishling::InvalidOutputError))
    end

    it "doesn't fire when the user's own squish_validate raises" do
      klass.squish_validate { |_result, **| raise ArgumentError, "mine" }
      stub_llm({ "label" => "ok" })

      expect { klass.call(text: "x") }.to raise_error(ArgumentError, "mine")
      expect(calls).to be_empty
    end
  end

  describe "squawk_on" do
    let(:attempts) { -> { calls.map { |call| [call[:metadata][:attempt], call[:error].class] } } }

    before { Squishling.configure { |c| c.squawk = recorder } }

    it "reports every attempt by default and with :all" do
      Squishling.configure { |c| c.squawk_on = :all }
      stub_llm({ "label" => 1 }, { "label" => "ok" })
      klass.call(text: "x")

      expect(attempts.call).to eq([[1, Squishling::InvalidOutputError], [2, NilClass]])
    end

    describe ":rejections" do
      before { Squishling.configure { |c| c.squawk_on = :rejections } }

      it "skips an accepted first attempt" do
        stub_llm({ "label" => "ok" })
        klass.call(text: "x")

        expect(calls).to be_empty
      end

      it "reports a rejection but not the accepted retry" do
        stub_llm({ "label" => 1 }, { "label" => "ok" })
        klass.call(text: "x")

        expect(attempts.call).to eq([[1, Squishling::InvalidOutputError]])
      end

      it "reports a failed request" do
        stub_llm(Squishling::LLMError.new("boom"), { "label" => "ok" })
        klass.call(text: "x")

        expect(attempts.call).to eq([[1, Squishling::LLMError]])
      end
    end

    describe ":retries" do
      before { Squishling.configure { |c| c.squawk_on = :retries } }

      it "skips an accepted first attempt" do
        stub_llm({ "label" => "ok" })
        klass.call(text: "x")

        expect(calls).to be_empty
      end

      it "reports a rejection and the accepted attempt after it" do
        stub_llm({ "label" => 1 }, { "label" => "ok" })
        klass.call(text: "x")

        expect(attempts.call).to eq([[1, Squishling::InvalidOutputError], [2, NilClass]])
      end
    end

    describe ":final" do
      before { Squishling.configure { |c| c.squawk_on = :final } }

      it "reports only the last attempt, whether it was accepted" do
        stub_llm({ "label" => 1 }, { "label" => "ok" })
        klass.call(text: "x")

        expect(attempts.call).to eq([[2, NilClass]])
      end

      it "or rejected" do
        stub_llm({ "label" => 1 }, { "label" => 2 })

        expect { klass.call(text: "x") }.to raise_error(Squishling::InvalidOutputError)
        expect(attempts.call).to eq([[2, Squishling::InvalidOutputError]])
      end
    end

    describe "a list" do
      it "reports an attempt when any condition holds" do
        Squishling.configure { |c| c.squawk_on = %i[rejections final] }
        stub_llm({ "label" => 1 }, { "label" => "ok" })
        klass.call(text: "x")

        expect(attempts.call).to eq([[1, Squishling::InvalidOutputError], [2, NilClass]])
      end

      it "skips an attempt that matches none" do
        Squishling.configure { |c| c.squawk_on = %i[rejections final] }
        klass.squishling(escalation: [{ model: "test-model", attempts: 3 }])
        stub_llm({ "label" => 1 }, { "label" => "ok" })
        klass.call(text: "x")

        expect(attempts.call).to eq([[1, Squishling::InvalidOutputError]])
      end

      it "replaces the level above instead of merging with it" do
        Squishling.configure { |c| c.squawk_on = %i[rejections final] }
        klass.squishling(squawk_on: [:final])
        stub_llm({ "label" => 1 }, { "label" => "ok" })
        klass.call(text: "x")

        expect(attempts.call).to eq([[2, NilClass]])
      end

      it "treats :all in a list as every attempt, and accepts duplicates" do
        Squishling.configure { |c| c.squawk_on = %i[all rejections rejections] }
        stub_llm({ "label" => "ok" })
        klass.call(text: "x")

        expect(attempts.call).to eq([[1, NilClass]])
      end

      it "doesn't report an accepted earlier attempt as :final" do
        klass.squishling(squawk_on: :final)
        stub_llm({ "label" => "ok" })
        klass.call(text: "x")

        expect(calls).to be_empty
      end

      it "is frozen, so a later change to the caller's array can't alter the setting" do
        conditions = [:rejections]
        klass.squishling(squawk_on: conditions)
        conditions << :all
        stub_llm({ "label" => "ok" })
        klass.call(text: "x")

        expect(calls).to be_empty
      end
    end

    describe "precedence" do
      it "prefers the method's value over the class's, and the class's over the configured one" do
        Squishling.configure { |c| c.squawk_on = :all }
        klass.squishling(squawk_on: :rejections)
        klass.squish(:other, squawk_on: :all) { string :label }
        klass.define_method(:other) { |text:| raise NotImplementedError, text }
        stub_llm({ "label" => "ok" }, { "label" => "ok" })
        klass.call(text: "x")
        expect(calls).to be_empty

        klass.new.other(text: "x")
        expect(calls.size).to eq(1)
      end

      it "is inherited by a subclass" do
        klass.squishling(squawk_on: :rejections)
        stub_llm({ "label" => "ok" })
        Class.new(klass).call(text: "x")

        expect(calls).to be_empty
      end

      it "filters a class's own hook when only the configuration sets it" do
        Squishling.configure { |c| c.squawk_on = :rejections }
        klass.squishling(squawk: recorder)
        stub_llm({ "label" => "ok" })
        klass.call(text: "x")

        expect(calls).to be_empty
      end

      it "carries through squish!" do
        klass.squishling(squawk_on: :rejections)
        klass.define_method(:call) { |text:| squish! if text }
        stub_llm({ "label" => "ok" })
        klass.call(text: "x")

        expect(calls).to be_empty
      end

      it "resets to :all when the configured value is set to nil" do
        Squishling.configure { |c| c.squawk_on = :rejections }
        Squishling.configure { |c| c.squawk_on = nil }

        expect(Squishling.config.squawk_on).to eq(:all)
      end
    end

    it "is harmless without a hook, and doesn't revive one that was silenced" do
      Squishling.configure { |c| c.squawk = nil }
      klass.squishling(squawk_on: :retries)
      stub_llm({ "label" => "ok" })
      expect(klass.call(text: "x").label).to eq("ok")

      klass.squishling(squawk: false, squawk_on: :all)
      Squishling.configure { |c| c.squawk = recorder }
      stub_llm({ "label" => 1 }, { "label" => "ok" })
      klass.call(text: "x")
      expect(calls).to be_empty
    end

    describe "validation" do
      it "rejects an unknown value at every level" do
        expect { Squishling.configure { |c| c.squawk_on = :errors } }
          .to raise_error(Squishling::ConfigurationError, /squawk_on must be one or a list of :all, .*:final/)
        expect { klass.squishling(squawk_on: "retries") }.to raise_error(Squishling::ConfigurationError, /squawk_on/)
        expect { klass.squish(:call, squawk_on: true) }.to raise_error(Squishling::ConfigurationError, /squawk_on/)
      end

      it "rejects an empty list or one with an unknown member" do
        expect { klass.squishling(squawk_on: []) }.to raise_error(Squishling::ConfigurationError, /squawk_on/)
        expect { klass.squishling(squawk_on: Set[:final]) }.to raise_error(Squishling::ConfigurationError, /squawk_on/)
        expect { klass.squishling(squawk_on: %i[final bogus]) }
          .to raise_error(Squishling::ConfigurationError, /got \[:final, :bogus\]/)
      end
    end
  end

  describe "validation" do
    it "names the class of a rejected hook, never its instance variables" do
      client = Class.new { def initialize = @access_token = "sk-LIVEKEY" }.new

      expect { Squishling.configure { |c| c.squawk = client } }
        .to raise_error(Squishling::ConfigurationError, /got an instance of/) { |e| expect(e.message).not_to include("sk-LIVEKEY") }
    end

    it "rejects a hook that can't be called" do
      expect { Squishling.configure { |c| c.squawk = "log it" } }
        .to raise_error(Squishling::ConfigurationError, /squawk must respond to call/)
      expect { klass.squishling(squawk: :log) }.to raise_error(Squishling::ConfigurationError, /squawk must respond/)
      expect { klass.squish(:call, squawk: 1) }.to raise_error(Squishling::ConfigurationError, /squawk must respond/)
    end

    it "rejects a hook that takes positional arguments" do
      expect { Squishling.configure { |c| c.squawk = ->(output, metadata, error) {} } }
        .to raise_error(Squishling::ConfigurationError, /keywords .* not positional/)
      expect { klass.squishling(squawk: proc { |output| output }) }
        .to raise_error(Squishling::ConfigurationError, /not positional/)
    end

    it "rejects a hook that requires a keyword it will never be given" do
      expect { Squishling.configure { |c| c.squawk = ->(output:, trace_id:) {} } }
        .to raise_error(Squishling::ConfigurationError, /unknown keyword\(s\) trace_id/)
      expect { klass.squishling(squawk: ->(*args) {}) }.to raise_error(Squishling::ConfigurationError, /not positional/)
    end

    it "accepts a splat that also captures keywords" do
      expect { Squishling.configure { |c| c.squawk = ->(*args, **opts) {} } }.not_to raise_error
    end

    it "accepts nil and false" do
      expect { Squishling.configure { |c| c.squawk = nil } }.not_to raise_error
      expect { Squishling.configure { |c| c.squawk = false } }.not_to raise_error
    end
  end
end
