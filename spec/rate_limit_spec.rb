# frozen_string_literal: true

require "logger"
require "squishling/testing"
require "stringio"

RSpec.describe "Squishling rate limits" do
  include Squishling::Testing::RSpec

  let(:answer) { { "label" => "ok" } }
  let(:rate_limit) { Squishling::RateLimitError.new("slow down", retry_after: 12) }
  let(:calls) { [] }
  let(:klass) do
    Class.new do
      include Squishling

      squishling escalation: [{ model: "flash", attempts: 3 }, "pro"]
      purpose "Classify."
      output_schema { string :label }
    end
  end

  describe Squishling::RateLimitError do
    it "is an LLMError carrying retry_after, which is nil unless given" do
      expect(rate_limit).to be_a(Squishling::LLMError).and have_attributes(message: "slow down", retry_after: 12)
      expect(described_class.new("x").retry_after).to be_nil
    end

    it "accepts only a non-negative number of seconds" do
      expect(described_class.new("x", retry_after: 1.5).retry_after).to eq(1.5)
      ["7", -1, Float::NAN, Float::INFINITY, Complex(1, 2)].each do |bad|
        expect { described_class.new("x", retry_after: bad) }.to raise_error(ArgumentError, /retry_after/)
      end
    end
  end

  describe "an escalation" do
    it "skips the rest of the step's attempts and moves on to the next step in a fresh chat" do
      chats = stub_llm(rate_limit, answer)

      expect(klass.call(text: "x").label).to eq("ok")
      expect(chats.map(&:model)).to eq(%w[flash pro])
      expect(chats.last.messages).to eq([JSON.generate(arguments: { text: "x" })])
    end

    it "still retries the same model after a failure that isn't a rate limit" do
      chats = stub_llm(Squishling::LLMError.new("5xx"), answer)

      klass.call(text: "x")
      expect(chats.map(&:model)).to eq(%w[flash flash])
    end

    it "raises the RateLimitError from the last step, with its retry_after" do
      stub_llm(rate_limit, rate_limit)

      expect { klass.call(text: "x") }.to raise_error(Squishling::RateLimitError) { |e| expect(e.retry_after).to eq(12) }
    end

    it "raises it straight away when the step is the only one, however many attempts it has" do
      klass.squishling(escalation: [{ model: "flash", attempts: 3 }])
      chats = stub_llm(rate_limit, answer)

      expect { klass.call(text: "x") }.to raise_error(rate_limit)
      expect(chats.size).to eq(1)
    end

    it "tells the next step about an earlier rejected output, as after any failed request" do
      chats = stub_llm({ "label" => 1 }, rate_limit, answer)

      expect(klass.call(text: "x").label).to eq("ok")
      expect(chats.map(&:model)).to eq(%w[flash pro])
      expect(chats.last.messages.first).to include('{"label":1}')
    end

    it "logs that it is escalating, naming the next step" do
      io = StringIO.new
      Squishling.configure { |c| c.logger = Logger.new(io) }
      stub_llm(rate_limit, answer)

      klass.call(text: "x")

      expect(io.string).to match(/attempt 1 of 4 \(flash\) failed, escalating to pro: .*slow down/)
    end

    it "goes to squish_fallback when no step is left, like any LLMError" do
      klass.squish_fallback { |error, **| { label: "#{error.class.name}:#{error.retry_after}" } }
      stub_llm(rate_limit, rate_limit)

      result = klass.call(text: "x")

      expect(result.label).to eq("Squishling::RateLimitError:12")
      expect(result).not_to be_squished
    end

    it "reports each failed attempt to squawk, final only for the one that ends the call" do
      Squishling.configure { |c| c.squawk = ->(**payload) { calls << payload } }
      stub_llm(rate_limit, rate_limit)

      expect { klass.call(text: "x") }.to raise_error(Squishling::RateLimitError)

      expect(calls.map { |call| call[:metadata].values_at(:attempt, :final, :model) })
        .to eq([[1, false, "flash"], [4, true, "pro"]])
      expect(calls.map { |call| call[:error] }).to all(be_a(Squishling::RateLimitError))
    end

    it "numbers the attempt it lands on in squawk, past the ones it skipped" do
      klass.squishling(escalation: [{ model: "flash", attempts: 2 }, "pro"])
      Squishling.configure { |c| c.squawk = ->(**payload) { calls << payload } }
      stub_llm(Squishling::LLMError.new("5xx"), rate_limit, answer)

      klass.call(text: "x")

      expect(calls.map { |call| call[:metadata].values_at(:attempt, :attempts, :final, :model) })
        .to eq([[1, 3, false, "flash"], [2, 3, false, "flash"], [3, 3, true, "pro"]])
    end

    it "reports a rate limit on the only step as the final attempt" do
      klass.squishling(escalation: [{ model: "flash", attempts: 3 }])
      Squishling.configure { |c| c.squawk = ->(**payload) { calls << payload } }
      stub_llm(rate_limit)

      expect { klass.call(text: "x") }.to raise_error(rate_limit)

      expect(calls.map { |call| call[:metadata].values_at(:attempt, :final) }).to eq([[1, true]])
    end
  end

  describe "samples" do
    let(:klass) do
      Class.new do
        include Squishling

        squishling harness: :squishsum, escalation: [{ model: "flash", attempts: 2 }, { model: "pro", attempts: 2 }]
        purpose "Classify."
        output_schema { string :label }
      end
    end

    it "raises a rate limited sample's error at once, with no retry on the same model" do
      fake = fake_squishling do |llm|
        llm.sample("a").fail(:rate_limit, retry_after: 5).reply(answer)
        llm.sample("b").reply(answer)
      end

      expect { klass.call(text: "x") }.to raise_error(Squishling::RateLimitError) { |e| expect(e.retry_after).to eq(5) }
      expect(fake.requests.map(&:sample)).to eq(%w[a b])
    end

    it "still retries a sample after another LLMError" do
      fake_squishling do |llm|
        llm.sample("a").fail(:server_error).reply(answer)
        llm.sample("b").reply(answer)
      end

      expect(klass.call(text: "x").label).to eq("ok")
    end
  end

  describe "a chat judge" do
    let(:klass) do
      Class.new do
        include Squishling

        squishling harness: { type: :judged_squishsum, judge: { model: "judge", attempts: 2 } },
          escalation: %w[flash pro]
        purpose "Classify."
        output_schema { string :label }
      end
    end

    it "raises the rate limit instead of asking the same judge model again" do
      fake = fake_squishling do |llm|
        llm.sample("a").reply({ "label" => "a" })
        llm.sample("b").reply({ "label" => "b" })
        llm.judge.fail(:rate_limit, retry_after: 4).reply({ "verdict" => "a", "reason" => "fine" })
      end

      expect { klass.call(text: "x") }.to raise_error(Squishling::RateLimitError) { |e| expect(e.retry_after).to eq(4) }
      expect(fake.requests.count { |request| request.role == :judge }).to eq(1)
    end
  end

  describe "a judge" do
    let(:klass) do
      Class.new do
        include Squishling

        squishling harness: { type: :judged_squishsum, judge: { model: "jev", type: :judgment, attempts: 2 } },
          escalation: %w[flash pro]
        purpose "Classify."
        output_schema { string :label }
      end
    end

    it "raises the rate limit instead of asking the same judge model again" do
      fake = fake_squishling do |llm|
        llm.sample("a").reply({ "label" => "a" })
        llm.sample("b").reply({ "label" => "b" })
        llm.judge.fail_judgment(:rate_limit).judgment(:a)
      end

      expect { klass.call(text: "x") }.to raise_error(Squishling::RateLimitError)
      expect(fake.requests.count { |request| request.role == :judge }).to eq(1)
    end
  end
end
