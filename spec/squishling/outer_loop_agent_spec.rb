# frozen_string_literal: true

RSpec.describe Squishling::OuterLoopAgent do
  let(:klass) do
    Class.new do
      include Squishling

      squishling escalation: ["claude-haiku-4-5", "claude-sonnet-5-5"]
      purpose "Triage the ticket."
      output_schema do
        string :priority
        string :team
      end

      def self.to_s = "TicketTriage"
    end
  end

  let(:high) { { "priority" => "high", "team" => "api" } }
  let(:low) { { "priority" => "low", "team" => "api" } }
  let(:bad) { { "priority" => 1 } }
  let(:events) { [] }

  # An outer-loop agent that records each request's Call, and what happened around it.
  let(:recorder) do
    log = events
    Object.new.tap do |agent|
      agent.define_singleton_method(:around) do |call, &block|
        log << [:before, call, Thread.current]
        block.call.tap { log << [:after, call, Thread.current] }
      end
    end
  end

  def calls
    events.select { |kind, *| kind == :before }.map { |_, call, _| call }
  end

  describe "by default" do
    it "leaves a full call untouched, on every harness, when the coolhand gem isn't installed" do
      hide_const("Coolhand")
      stub_llm(high)
      expect(klass.call(text: "x").priority).to eq("high")

      klass.squishling(harness: :squishsum)
      stub_llm_chats([high], [high])
      expect(klass.call(text: "x").priority).to eq("high")

      klass.squishling(harness: :judged_squishsum)
      stub_llm_chats([high], [low], [{ "verdict" => "a", "reason" => "outage" }])
      expect(klass.call(text: "x").priority).to eq("high")
    end

    it "wraps nothing when Coolhand isn't loaded" do
      expect(Squishling::OuterLoopAgent.resolve(Squishling.config.outer_loop_agent)).to be_nil
      expect(Squishling::OuterLoopAgent.around(nil) { :request }).to eq(:request)
    end
  end

  describe "configuring" do
    it "accepts an object that responds to around, :coolhand, false, and nil" do
      stub_const("Coolhand", Module.new { def self.with_context(**) = yield })

      [recorder, :coolhand, false, nil].each do |agent|
        Squishling.configure { |c| c.outer_loop_agent = agent }
        expect(Squishling.config.outer_loop_agent).to eq(agent)
      end
    end

    it "names the class of a rejected object, never its instance variables" do
      client = Class.new { def initialize = @access_token = "sk-LIVEKEY" }.new

      expect { Squishling.configure { |c| c.outer_loop_agent = client } }
        .to raise_error(Squishling::ConfigurationError, /got an instance of/) { |e| expect(e.message).not_to include("sk-LIVEKEY") }
    end

    it "rejects anything else at setup" do
      expect { Squishling.configure { |c| c.outer_loop_agent = :datadog } }
        .to raise_error(Squishling::ConfigurationError, /outer-loop agent must be one of :coolhand/)
      expect { Squishling.configure { |c| c.outer_loop_agent = Object.new } }
        .to raise_error(Squishling::ConfigurationError, /outer-loop agent must respond to around/)
      expect { Squishling.configure { |c| c.outer_loop_agent = ->(call) {} } }
        .to raise_error(Squishling::ConfigurationError, /outer-loop agent must respond to around/)
    end
  end

  describe "an outer-loop agent that takes rejected output" do
    let(:rejections) { [] }
    let(:watcher) do
      log = rejections
      Object.new.tap do |agent|
        agent.define_singleton_method(:around) { |_call, &block| block.call }
        agent.define_singleton_method(:invalid_output) { |rejection| log << rejection }
      end
    end

    before { Squishling.configure { |c| c.outer_loop_agent = watcher } }

    it "is told each rejected response with its request and the messages, not the response" do
      stub_llm({ "priority" => "super-secret", "team" => 1 }, high)

      klass.call(text: "x")

      expect(rejections.size).to eq(1)
      rejection = rejections.first
      expect(rejection).to have_attributes(label: "TicketTriage#call", role: nil, sample: nil, attempt: 1, attempts: 2,
        model: "claude-haiku-4-5")
      expect(rejection.request_id).to eq("#{rejection.call_id}.1")
      expect(rejection.errors).to all(be_a(Squishling::InvalidOutputError::Detail))
      expect(rejection.errors.map(&:source)).to eq([:schema])
      expect(rejection.errors.map(&:message).join).not_to include("super-secret")
      expect(rejection.to_h.values.join).not_to include("super-secret")
    end

    it "is told of every rejection, including the last one before the error is raised" do
      stub_llm(bad, bad)

      expect { klass.call(text: "x") }.to raise_error(Squishling::InvalidOutputError)

      expect(rejections.map(&:attempt)).to eq([1, 2])
      expect(rejections.map(&:request_id)).to eq(rejections.map { |r| "#{r.call_id}.#{r.attempt}" })
    end

    it "reports the messages of a squish_validate check and a field validate: rule" do
      klass.output_schema { string :priority, validate: ->(value, **) { "must not be #{value}" if value == "low" } }
      klass.squish_validate { |result| "team #{result.priority} is unknown" if result.priority == "high" }
      stub_llm({ "priority" => "low" }, { "priority" => "high" }, { "priority" => "mid" })

      klass.squishling(escalation: [{ model: "test-model", attempts: 3 }])
      klass.call(text: "x")

      expect(rejections.map { |r| r.errors.map { |e| [e.source, e.message] } }).to eq([
        [[:validator, "priority: must not be low"]],
        [[:validator, "team high is unknown"]]
      ])
    end

    it "says nothing for a response that passes or a request that failed" do
      stub_llm(Squishling::LLMError.new("rate limited"), high)

      klass.call(text: "x")

      expect(rejections).to be_empty
    end

    it "names the sample of a squishsum harness" do
      klass.squishling(harness: :squishsum, escalation: [{ model: "test-model", attempts: 2 }])
      stub_llm_chats([bad, high], [high])

      klass.call(text: "x")

      expect(rejections.size).to eq(1)
      expect(rejections.first).to have_attributes(role: :sample, sample: "a", attempt: 1, attempts: 2)
    end

    it "is not needed: an outer-loop agent without it still works" do
      Squishling.configure { |c| c.outer_loop_agent = recorder }
      stub_llm(bad, high)

      expect(klass.call(text: "x").priority).to eq("high")
    end
  end

  describe "a custom outer-loop agent" do
    before { Squishling.configure { |c| c.outer_loop_agent = recorder } }

    it "wraps the request and is told where it sits" do
      stub_llm(bad, high)

      expect(klass.call(text: "x").priority).to eq("high")

      expect(events.map(&:first)).to eq(%i[before after before after])
      call_id = calls.first.call_id
      expect(calls).to eq([
        Squishling::OuterLoopAgent::Call.new(label: "TicketTriage#call", purpose: "Triage the ticket.",
          harness: :escalation, handed_off: false, role: nil, sample: nil, attempt: 1, attempts: 2,
          model: "claude-haiku-4-5", provider: nil, request: :chat, call_id:, request_id: "#{call_id}.1"),
        Squishling::OuterLoopAgent::Call.new(label: "TicketTriage#call", purpose: "Triage the ticket.",
          harness: :escalation, handed_off: false, role: nil, sample: nil, attempt: 2, attempts: 2,
          model: "claude-sonnet-5-5", provider: nil, request: :chat, call_id:, request_id: "#{call_id}.2")
      ])
    end

    it "names each call, and each of its requests, so a later report can find the request" do
      stub_llm(high, high)
      klass.call(text: "x")
      klass.call(text: "y")

      first, second = calls.map(&:call_id)
      expect(first).to match(/\A\h{8}-\h{4}-\h{4}-\h{4}-\h{12}\z/)
      expect(second).not_to eq(first)
      expect(calls.map(&:request_id)).to eq(["#{first}.1", "#{second}.1"])
      expect(calls.map(&:apprentice)).to eq([false, false])
    end

    it "reports a declared provider, and counts repeated attempts on one model" do
      klass.squishling(escalation: [{ model: "test-model", provider: :openai, attempts: 2 }])
      stub_llm(bad, high)

      klass.call(text: "x")

      expect(calls.map { |call| [call.provider, call.model, call.attempt, call.attempts] })
        .to eq([[:openai, "test-model", 1, 2], [:openai, "test-model", 2, 2]])
    end

    it "runs the request inside the outer-loop agent" do
      order = []
      agent = Object.new
      agent.define_singleton_method(:around) do |_call, &block|
        order << :enter
        block.call.tap { order << :exit }
      end
      Squishling.configure { |c| c.outer_loop_agent = agent }
      stub_llm_chats([high], on_ask: ->(_) { order << :request })

      klass.call(text: "x")

      expect(order).to eq(%i[enter request exit])
    end

    it "lets its own exceptions propagate unchanged" do
      boom = Class.new(StandardError)
      agent = Object.new
      agent.define_singleton_method(:around) { |_call, &_block| raise boom, "outer-loop agent broke" }
      Squishling.configure { |c| c.outer_loop_agent = agent }
      stub_llm(high)

      expect { klass.call(text: "x") }.to raise_error(boom, "outer-loop agent broke")
    end

    it "doesn't map its own errors onto LLMError" do
      [IOError.new("exporter down"), Squishling::LLMError.new("exporter 500")].each do |error|
        agent = Object.new
        agent.define_singleton_method(:around) { |_call, &_block| raise error }
        Squishling.configure { |c| c.outer_loop_agent = agent }
        stub_llm(high)

        expect { klass.call(text: "x") }.to raise_error(error.class) { |e| expect(e).to equal(error) }
      end
    end

    it "gets the request's token usage and model back from the yield, not the response" do
      seen = []
      agent = Object.new
      agent.define_singleton_method(:around) { |_call, &block| seen << block.call }
      Squishling.configure { |c| c.outer_loop_agent = agent }
      tokens = { input_tokens: 120, output_tokens: 34 }
      stub_llm(FakeChat::Response.new(high, "claude-haiku-4-5", tokens))

      expect(klass.call(text: "x").priority).to eq("high")
      expect(seen).to eq([Squishling::OuterLoopAgent::Usage.new(input_tokens: 120, output_tokens: 34,
        model: "claude-haiku-4-5")])
    end

    it "carries the prompt cache's token counts, nil when the provider reports none" do
      seen = []
      agent = Object.new
      agent.define_singleton_method(:around) { |_call, &block| seen << block.call }
      Squishling.configure { |c| c.outer_loop_agent = agent }
      tokens = { input_tokens: 20, output_tokens: 3, cache_read_tokens: 100, cache_write_tokens: 0 }
      stub_llm(FakeChat::Response.new(high, "claude-haiku-4-5", tokens), high)

      klass.call(text: "x")
      klass.call(text: "y")

      expect(seen.first).to have_attributes(cache_read_tokens: 100, cache_write_tokens: 0)
      expect(seen.last).to have_attributes(cache_read_tokens: nil, cache_write_tokens: nil)
    end

    it "reports unreported counts as nil, and ignores what the outer-loop agent returns" do
      seen = []
      agent = Object.new
      agent.define_singleton_method(:around) do |_call, &block|
        seen << block.call
        :not_the_response
      end
      Squishling.configure { |c| c.outer_loop_agent = agent }
      stub_llm(high)

      expect(klass.call(text: "x").priority).to eq("high")
      expect(seen.first).to have_attributes(input_tokens: nil, output_tokens: nil)
    end

    it "reads usage off an Adapter::Response, and off a judgment that carries a token object" do
      response = Squishling::Adapter::Response.new(content: "{}", model: "claude-haiku-4-5",
        tokens: { input_tokens: 7, output_tokens: 3 })
      judgment = Struct.new(:tokens, :model).new(Struct.new(:input, :output).new(5, 2), "jev-latest")
      bare = Struct.new(:model).new("jev-latest")

      expect(Squishling::OuterLoopAgent.send(:usage, response))
        .to eq(Squishling::OuterLoopAgent::Usage.new(input_tokens: 7, output_tokens: 3, model: "claude-haiku-4-5"))
      expect(Squishling::OuterLoopAgent.send(:usage, judgment))
        .to eq(Squishling::OuterLoopAgent::Usage.new(input_tokens: 5, output_tokens: 2, model: "jev-latest"))
      expect(Squishling::OuterLoopAgent.send(:usage, bare))
        .to have_attributes(model: "jev-latest", input_tokens: nil, output_tokens: nil)
    end

    it "raises the request's error again when the outer-loop agent rescues it" do
      agent = Object.new
      agent.define_singleton_method(:around) do |_call, &block|
        block.call
      rescue StandardError
        nil
      end
      Squishling.configure { |c| c.outer_loop_agent = agent }
      stub_llm(Squishling::LLMError.new("down"), Squishling::LLMError.new("down"))

      expect { klass.call(text: "x") }.to raise_error(Squishling::LLMError)
    end

    it "gives a System One judge's outer-loop agent its usage too" do
      seen = []
      agent = Object.new
      agent.define_singleton_method(:around) { |call, &block| seen << [call.request, block.call] }
      Squishling.configure { |c| c.outer_loop_agent = agent }
      klass.squishling(harness: { type: :judged_squishsum,
                                  judge: { model: "jev-latest", type: :judgment, min_confidence: 0.8 } })
      stub_llm_chats([high], [low])
      stub_judgment({ choice: :a, probabilities: { a: 0.9, b: 0.05, neither: 0.05 } })

      klass.call(text: "x")

      expect(seen.last).to match([:judgment, an_instance_of(Squishling::OuterLoopAgent::Usage)])
    end

    it "raises ConfigurationError, sending one request, when it yields twice" do
      agent = Object.new
      agent.define_singleton_method(:around) { |_call, &block| [block.call, block.call] }
      Squishling.configure { |c| c.outer_loop_agent = agent }
      chats = stub_llm(high, high)

      expect { klass.call(text: "x") }.to raise_error(Squishling::ConfigurationError, /must yield only once/)
      expect(chats.sum { |chat| chat.messages.size }).to eq(1)
    end

    it "raises ConfigurationError even when the outer-loop agent rescues the second yield" do
      agent = Object.new
      agent.define_singleton_method(:around) do |_call, &block|
        block.call
        begin
          block.call
        rescue StandardError
          nil
        end
      end
      Squishling.configure { |c| c.outer_loop_agent = agent }
      stub_llm(high, high)

      expect { klass.call(text: "x") }.to raise_error(Squishling::ConfigurationError, /must yield only once/)
    end

    it "raises ConfigurationError when it never yields" do
      agent = Object.new
      agent.define_singleton_method(:around) { |_call, &_block| nil }
      Squishling.configure { |c| c.outer_loop_agent = agent }
      stub_llm(high)

      expect { klass.call(text: "x") }
        .to raise_error(Squishling::ConfigurationError, /TicketTriage#call: .* around must yield/)
    end

    it "leaves failed requests mapped onto Squishling's errors" do
      stub_llm(Squishling::LLMError.new("provider down"), Squishling::LLMError.new("provider down"))

      expect { klass.call(text: "x") }.to raise_error(Squishling::LLMError)
      expect(events.map(&:first)).to eq(%i[before before])
    end

    it "names the harness of a custom one" do
      Squishling.register_harness(:once) do
        def call(run)
          run.escalate
        end
      end
      klass.squishling(harness: :once)
      stub_llm(high)

      klass.call(text: "x")

      expect(calls.map(&:harness)).to eq([:once])
    end

    it "is skipped on the deterministic path" do
      klass.squish_when { false }
      klass.define_method(:call) { |text:| result(priority: "low", team: text) }

      klass.call(text: "x")

      expect(events).to be_empty
    end

    it "is off with outer_loop_agent = false even when Coolhand is configured" do
      stub_const("Coolhand", Module.new)
      Squishling.configure { |c| c.outer_loop_agent = false }
      stub_llm(high)

      klass.call(text: "x")

      expect(events).to be_empty
    end
  end

  describe "the harnesses" do
    before { Squishling.configure { |c| c.outer_loop_agent = recorder } }

    it "names samples a and b and wraps each on the worker thread that makes the request" do
      klass.squishling(harness: :squishsum)
      ask_threads = Queue.new
      stub_llm_chats([high], [high], on_ask: ->(_) { ask_threads << Thread.current })

      klass.call(text: "x")

      sampled = events.select { |kind, call, _| kind == :before && call.role == :sample }
      expect(sampled.map { |_, call, _| call.sample }).to contain_exactly("a", "b")
      expect(sampled.map { |_, call, _| call.attempt }).to all(eq(1))
      expect(sampled.map { |_, _, thread| thread }).to all(satisfy { |thread| !thread.equal?(Thread.current) })
      expect(sampled.map { |_, _, thread| thread }).to match_array(Array.new(ask_threads.size) { ask_threads.pop })
    end

    it "propagates an outer-loop agent's exception from a sample's worker thread, past the fallback" do
      boom = Class.new(StandardError)
      agent = Object.new
      agent.define_singleton_method(:around) { |_call, &_block| raise boom, "outer-loop agent broke" }
      Squishling.configure { |c| c.outer_loop_agent = agent }
      klass.squishling(harness: :squishsum)
      klass.squish_fallback { |**| raise "fallback must not run" }
      stub_llm_chats([high], [high])

      expect { klass.call(text: "x") }.to raise_error(boom, "outer-loop agent broke")
    end

    it "names a chat judge" do
      klass.squishling(harness: :judged_squishsum)
      stub_llm_chats([high], [low], [{ "verdict" => "a", "reason" => "outage" }])

      klass.call(text: "x")

      expect(calls.map(&:role)).to contain_exactly(:sample, :sample, :judge)
      judge = calls.find { |call| call.role == :judge }
      expect(judge).to have_attributes(harness: :judged_squishsum, model: "claude-sonnet-5-5", request: :chat,
        attempt: 1, attempts: 1)
    end

    it "counts a multi-step judge's attempts" do
      klass.squishling(harness: { type: :judged_squishsum, judge: { model: "claude-opus-5-5", attempts: 2 } })
      stub_llm_chats([high], [low], [{ "verdict" => "x", "reason" => "r" }, { "verdict" => "a", "reason" => "r" }])

      klass.call(text: "x")

      judged = calls.select { |call| call.role == :judge }
      expect(judged.map { |call| [call.attempt, call.attempts] }).to eq([[1, 2], [2, 2]])
    end

    it "names a System One judge, wrapped on the calling thread" do
      klass.squishling(harness: { type: :judged_squishsum,
                                  judge: { model: "jev-latest", type: :judgment, min_confidence: 0.8 } })
      stub_llm_chats([high], [low])
      stub_judgment({ choice: :a, probabilities: { a: 0.9, b: 0.05, neither: 0.05 } })

      klass.call(text: "x")

      judge = calls.find { |call| call.role == :judge }
      expect(judge).to have_attributes(model: "jev-latest", request: :judgment, harness: :judged_squishsum)
      expect(events.find { |_, call, _| call.role == :judge }.last).to equal(Thread.current)
    end
  end

  describe "the data an agent is given" do
    it "builds an Exposure without goal:, by keywords or by position, as before goal was added" do
      members = Squishling::OuterLoopAgent::Exposure.members - [:goal]
      values = members.map(&:to_s)

      by_keyword = Squishling::OuterLoopAgent::Exposure.new(**members.zip(values).to_h)
      by_position = Squishling::OuterLoopAgent::Exposure.new(*values)

      expect(by_keyword.goal).to be_nil
      expect(by_keyword.to_h).to include(goal: nil, experiment: "experiment", occurred_at: "occurred_at")
      expect(by_position).to eq(by_keyword)
      expect(by_keyword.with(goal: "Decide").goal).to eq("Decide")
    end

    it "builds an Apprentice::Review from its first seven members, with no goal" do
      review = Squishling::Apprentice::Review.new(label: "Triage#call", call_id: "c", request_id: "c.1", model: "m",
        ruby: {}, match: true, error: nil)

      expect(review).to have_attributes(goal: nil, report_baseline_output: true, request_ids: [])
    end
  end
end
