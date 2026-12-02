# frozen_string_literal: true

require "logger"

RSpec.describe Squishling::OuterLoopAgents::Coolhand do
  let(:declared) { [] }
  let(:feedback) { [] }
  let(:service_calls) { [] }
  let(:log) { StringIO.new }
  let(:settings) { Struct.new(:api_key, :enabled).new("key", true) }
  let(:klass) do
    Class.new do
      include Squishling

      squishling model: "sonnet"
      purpose "Triage the ticket."
      output_schema do
        string :priority
      end

      def self.to_s = "Triage"

      squish_experiment :haiku do
        hypothesis "Haiku is enough", lowers: :cost, holds: %i[feedback failures]
        window starts_at: "2000-01-01", ends_at: "2999-01-01"
        split_by :account_id
        challenger traffic_percent: 20, model: "haiku"
      end
    end
  end
  let(:fingerprint) { klass.squishling_experiment(:call).fingerprint }

  # The coolhand gem as it would be with experiment support: with_context takes experiment tags, and
  # experiment_service records what it is given.
  def coolhand_gem(tags: true, service: true)
    log_declared = declared
    sent = feedback
    calls = service_calls
    config = settings
    feedback_service = Object.new.tap do |object|
      object.define_singleton_method(:create_feedback) do |hash|
        sent << hash
      end
    end
    experiment_service = Object.new.tap do |object|
      %i[register expose ended].each do |name|
        object.define_singleton_method(name) { |payload| calls << [name, payload] }
      end
    end
    Module.new do
      if tags
        define_singleton_method(:with_context) do |client_unique_id: nil, experiment_key: nil, arm: nil,
                                                   fingerprint: nil, **, &block|
          log_declared << { client_unique_id:, experiment_key:, arm:, fingerprint: }.compact
          block.call
        end
      else
        define_singleton_method(:with_context) do |reporter: nil, workload: nil, template: nil, client_unique_id: nil,
                                                   &block|
          [reporter, workload, template] # the keywords the gem takes, unused here
          log_declared << { client_unique_id: }.compact
          block.call
        end
      end
      define_singleton_method(:configuration) { config }
      define_singleton_method(:feedback_service) { feedback_service }
      define_singleton_method(:experiment_service) { experiment_service } if service
    end
  end

  before { Squishling.config.logger = Logger.new(log) }

  def challenger(&)
    Squishling::Experiment.forcing(klass, :haiku, :challenger, &)
  end

  def answer_by_model(replies)
    stub_llm
    fake_adapter.responder = ->(request) { replies.fetch(request.model) }
  end

  it "tags each log with the experiment, registers it once, and sends every exposure" do
    stub_const("Coolhand", coolhand_gem)
    answer_by_model("haiku" => { "priority" => "low" })

    2.times { |n| challenger { Squishling.with_call_id("c#{n}") { klass.call(text: "x", account_id: "a#{n}") } } }

    expect(declared).to eq([
      { client_unique_id: "c0.1", experiment_key: "Triage#call/haiku", arm: "challenger", fingerprint: },
      { client_unique_id: "c1.1", experiment_key: "Triage#call/haiku", arm: "challenger", fingerprint: }
    ])
    expect(service_calls.map(&:first)).to eq(%i[register expose expose])
    registration = service_calls.first.last
    expect(registration).to include(
      type: "experiment.registered", experiment_key: "Triage#call/haiku", name: "haiku", workload: "Triage#call",
      fingerprint:, window: { starts_at: "2000-01-01T00:00:00.000Z", ends_at: "2999-01-01T00:00:00.000Z" },
      unit: { kind: "input", name: "account_id" }, traffic_percent: 20.0,
      challenger: { changed: ["model"], settings: { "model" => "haiku" } }, squawk_on_end: false,
      squishling_version: Squishling::VERSION
    )
    expect(registration[:hypothesis]).to eq(text: "Haiku is enough", lowers: ["cost"], raises: [],
      holds: %w[feedback failures])
    exposure = service_calls[1].last
    expect(exposure).to include(type: "experiment.exposure", experiment_key: "Triage#call/haiku", fingerprint:,
      arm: "challenger", traffic_percent: 20.0, call_id: "c0", request_ids: ["c0.1"], accepted_request_id: "c0.1")
    expect(exposure[:unit_bucket]).to be_between(0, 9_999)
    expect(exposure[:facts]).to include(squished: true, reverted: false, attempts: 1)
    expect(exposure.keys).not_to include(:unit, :inputs, :output)
    expect(feedback).to be_empty
  end

  it "registers again when the challenger changes" do
    stub_const("Coolhand", coolhand_gem)
    answer_by_model("haiku" => { "priority" => "low" })
    challenger { klass.call(text: "x", account_id: "a") }

    expect(described_class.registered?("Triage#call/haiku", fingerprint, 20.0)).to be(true)
    expect(described_class.registered?("Triage#call/haiku", "new", 20.0)).to be(false)
    expect(described_class.registered?("Triage#call/haiku", fingerprint, 50.0)).to be(false)
  end

  it "registers again after a ramp, which keeps the fingerprint" do
    stub_const("Coolhand", coolhand_gem)
    answer_by_model("haiku" => { "priority" => "low" })
    challenger { klass.call(text: "x", account_id: "a") }
    ramped = Class.new(klass) do
      def self.to_s = "Triage"
    end
    ramped.squish_experiment(:haiku, on: :call) do
      hypothesis "Haiku is enough", lowers: :cost, holds: %i[feedback failures]
      window starts_at: "2000-01-01", ends_at: "2999-01-01"
      split_by :account_id
      challenger traffic_percent: 50, model: "haiku"
    end

    Squishling::Experiment.forcing(ramped, :haiku, :challenger) { ramped.call(text: "x", account_id: "a") }

    registrations = service_calls.filter_map { |name, payload| payload if name == :register }
    expect(registrations.map { |payload| payload[:traffic_percent] }).to eq([20.0, 50.0])
    expect(registrations.map { |payload| payload[:fingerprint] }.uniq.size).to eq(1)
  end

  it "sends a registration that failed again with the next exposure" do
    gem = coolhand_gem
    calls = service_calls
    failing = Object.new
    attempts = 0
    failing.define_singleton_method(:register) do |payload|
      attempts += 1
      raise IOError, "down" if attempts == 1

      calls << [:register, payload]
    end
    failing.define_singleton_method(:expose) { |payload| calls << [:expose, payload] }
    gem.define_singleton_method(:experiment_service) { failing }
    stub_const("Coolhand", gem)
    answer_by_model("haiku" => { "priority" => "low" })

    2.times { challenger { klass.call(text: "x", account_id: "a") } }

    expect(service_calls.map(&:first)).to eq(%i[register expose])
    expect(log.string).to include("Coolhand experiment data was not sent (IOError)")
  end

  it "doesn't tag logs with a gem that takes experiment_key: but not arm: and fingerprint:" do
    log_declared = declared
    config = settings
    gem = Module.new do
      define_singleton_method(:with_context) do |client_unique_id: nil, experiment_key: nil, **, &block|
        log_declared << { client_unique_id:, experiment_key: }.compact
        block.call
      end
      define_singleton_method(:configuration) { config }
    end
    stub_const("Coolhand", gem)
    answer_by_model("haiku" => { "priority" => "low" })

    challenger { klass.call(text: "x", account_id: "a") }

    expect(declared.first).not_to have_key(:experiment_key)
  end

  it "dislikes the challenger's last request when it reverted, marked as an agent's" do
    stub_const("Coolhand", coolhand_gem)
    answer_by_model("haiku" => { "priority" => 1 }, "sonnet" => { "priority" => "high" })

    challenger { Squishling.with_call_id("c9") { klass.call(text: "x", account_id: "a") } }
    described_class.drain(timeout: 5)

    loss = feedback.find { |hash| hash[:explanation].start_with?("Triage#call/haiku: the challenger failed") }
    expect(loss).to include(client_unique_id: "c9.1", sentiment: "dislike", creator_unique_id: "squishling-experiment",
      creator_type: "agent")
    expect(loss[:explanation]).to include("(Squishling::InvalidOutputError), so the champion answered")
    expect(service_calls.last.last[:facts]).to include(reverted: true, error: "Squishling::InvalidOutputError")
  end

  it "sends no loss feedback with coolhand_rejection_feedback off" do
    stub_const("Coolhand", coolhand_gem)
    Squishling.config.coolhand_rejection_feedback = false
    answer_by_model("haiku" => { "priority" => 1 }, "sonnet" => { "priority" => "high" })

    challenger { klass.call(text: "x", account_id: "a") }
    described_class.drain(timeout: 5)

    expect(feedback).to be_empty
    expect(service_calls.last.last[:facts]).to include(reverted: true, error_message: nil)
  end

  it "tells the experiment service when the window has closed" do
    stub_const("Coolhand", coolhand_gem)
    ending = Squishling::OuterLoopAgent::ExperimentEnd.new(experiment: "Triage#call/haiku", name: :haiku,
      label: "Triage#call", fingerprint:, ends_at: Time.utc(2999, 1, 1), noticed_at: Time.utc(2999, 1, 1, 0, 5))

    described_class.new.experiment_ended(ending)

    expect(service_calls).to eq([[:ended, { type: "experiment.ended", experiment_key: "Triage#call/haiku",
                                            fingerprint:, ended_at: "2999-01-01T00:00:00.000Z",
                                            noticed_at: "2999-01-01T00:05:00.000Z" }]])
  end

  it "sends only what an older gem takes: no tags, no experiment service" do
    stub_const("Coolhand", coolhand_gem(tags: false, service: false))
    answer_by_model("haiku" => { "priority" => "low" })

    challenger { Squishling.with_call_id("c1") { klass.call(text: "x", account_id: "a") } }
    described_class.new.experiment_ended(
      Squishling::OuterLoopAgent::ExperimentEnd.new(experiment: "k", name: :haiku, label: "Triage#call",
        fingerprint:, ends_at: Time.now, noticed_at: Time.now)
    )

    expect(declared).to eq([{ client_unique_id: "c1.1" }])
    expect(service_calls).to be_empty
  end

  it "logs a service that fails, without failing the call" do
    gem = coolhand_gem
    gem.define_singleton_method(:experiment_service) { raise IOError, "down" }
    stub_const("Coolhand", gem)
    answer_by_model("haiku" => { "priority" => "low" })

    expect(challenger { klass.call(text: "x", account_id: "a").priority }).to eq("low")
    expect(log.string).to include("Coolhand experiment data was not sent (IOError)")
  end

  def sole_reverted_error
    exposures = service_calls.filter_map { |name, payload| payload if name == :expose }
    expect(exposures.size).to eq(1)
    exposures.first.dig(:facts, :error)
  end

  describe "keys Coolhand can take" do
    it "takes a namespaced class and a bang or predicate method, up to 255 characters" do
      expect(described_class.experiment_key?("Ns::Triage#call!/haiku")).to be(true)
      expect(described_class.experiment_key?("Ns::Triage#valid?/haiku")).to be(true)
      expect(described_class.experiment_key?("N#{'a' * 254}")).to be(true)
      expect(described_class.experiment_key?("N#{'a' * 255}")).to be(false)
      expect(described_class.experiment_key?("Ns::Calc#+/haiku")).to be(false)
      expect(described_class.experiment_key?("#<Class:0x1>#call/haiku")).to be(false)
    end

    it "runs an experiment Coolhand can't take, untagged and unsent, and says so once" do
      stub_const("Coolhand", coolhand_gem)
      calc = stub_const("Ns::Calc", Class.new do
        include Squishling

        squishling model: "sonnet"
        purpose "Add."
        squish(:+) { string :priority }

        squish_experiment :haiku, on: :+ do
          hypothesis "x", lowers: :cost
          window ends_at: "2999-01-01"
          challenger traffic_percent: 50, model: "haiku"
        end
      end)
      answer_by_model("haiku" => { "priority" => "low" })

      2.times { Squishling::Experiment.forcing(calc, :haiku, :challenger) { calc.new + 1 } }

      expect(declared.map(&:keys).flatten).not_to include(:experiment_key)
      expect(service_calls).to be_empty
      expect(log.string.scan("Coolhand can't take the experiment key").size).to eq(1)
    end
  end

  describe "never breaking a call" do
    it "makes the request without the declaration when with_context raises before it, and says so once" do
      gem = coolhand_gem
      gem.define_singleton_method(:with_context) { |**| raise ArgumentError, "unknown keyword: :fingerprint" }
      stub_const("Coolhand", gem)
      answer_by_model("haiku" => { "priority" => "low" })

      2.times { expect(challenger { klass.call(text: "x", account_id: "a").priority }).to eq("low") }
      expect(log.string.scan("Coolhand.with_context raised ArgumentError").size).to eq(1)
    end

    it "keeps the response when with_context raises after the request" do
      gem = coolhand_gem
      gem.define_singleton_method(:with_context) do |**, &block|
        block.call
        raise IOError, "log queue closed"
      end
      stub_const("Coolhand", gem)
      answer_by_model("haiku" => { "priority" => "low" })

      expect(challenger { klass.call(text: "x", account_id: "a").priority }).to eq("low")
      expect(log.string).to include("Coolhand.with_context raised IOError")
    end

    it "keeps the request's own error when with_context raises while it unwinds" do
      gem = coolhand_gem
      gem.define_singleton_method(:with_context) do |**, &block|
        block.call
      ensure
        raise IOError, "log queue closed"
      end
      stub_const("Coolhand", gem)
      answer_by_model("haiku" => Squishling::LLMError.new("down"), "sonnet" => { "priority" => "high" })

      # Reverted to the champion, as without Coolhand.
      expect(challenger { klass.call(text: "x", account_id: "a").priority }).to eq("high")
      expect(sole_reverted_error).to eq("Squishling::LLMError")
    end

    it "gives a request error raised after with_context failed no cause from Coolhand" do
      gem = coolhand_gem
      gem.define_singleton_method(:with_context) { |**| raise ArgumentError, "unknown keyword: :fingerprint" }
      stub_const("Coolhand", gem)
      answer_by_model("haiku" => Squishling::ConfigurationError.new("bad key"))

      expect { challenger { klass.call(text: "x", account_id: "a") } }
        .to raise_error(Squishling::ConfigurationError) do |error|
        chain = []
        cause = error.cause
        (chain << cause) && (cause = cause.cause) while cause
        expect(chain.grep(ArgumentError)).to be_empty # the gem's error isn't in the chain
        expect(log.string).to include("Coolhand.with_context raised ArgumentError")
      end
    end

    it "raises the request's own error when with_context swallows it" do
      gem = coolhand_gem
      gem.define_singleton_method(:with_context) do |**, &block|
        block.call
      rescue Exception # rubocop:disable Lint/RescueException -- a gem that swallows everything
        nil
      end
      stub_const("Coolhand", gem)
      answer_by_model("haiku" => Squishling::ConfigurationError.new("bad key"))

      expect { challenger { klass.call(text: "x", account_id: "a") } }
        .to raise_error(Squishling::ConfigurationError, "bad key")
    end

    it "makes the request once when with_context runs the block twice, and once when it never runs it" do
      twice = coolhand_gem
      twice.define_singleton_method(:with_context) do |**, &block|
        block.call
        block.call
      end
      stub_const("Coolhand", twice)
      answer_by_model("haiku" => { "priority" => "low" })
      expect(challenger { klass.call(text: "x", account_id: "a").priority }).to eq("low")
      expect(fake_adapter.chats.size).to eq(1)

      never = coolhand_gem
      never.define_singleton_method(:with_context) { |**| nil }
      stub_const("Coolhand", never)
      answer_by_model("haiku" => { "priority" => "low" })
      expect(challenger { klass.call(text: "x", account_id: "a").priority }).to eq("low")
      expect(fake_adapter.chats.size).to eq(1)
      expect(log.string).to include("Coolhand.with_context didn't run the request")
    end

    it "logs, without raising into the call, feedback that can't even be queued" do
      stub_const("Coolhand", coolhand_gem)
      allow(described_class).to receive(:feedback_runner).and_raise(RuntimeError, "no worker")
      answer_by_model("haiku" => { "priority" => 1 }, "sonnet" => { "priority" => "high" })

      expect(challenger { klass.call(text: "x", account_id: "a").priority }).to eq("high")
      # The rejected reply's feedback and the revert's.
      expect(log.string.scan("Coolhand feedback was not sent (RuntimeError)").size).to eq(2)
    end

    it "lets the request's own error through with_context" do
      stub_const("Coolhand", coolhand_gem)
      answer_by_model("haiku" => Squishling::ConfigurationError.new("bad key"))

      expect { challenger { klass.call(text: "x", account_id: "a") } }
        .to raise_error(Squishling::ConfigurationError, "bad key")
      expect(log.string).not_to include("with_context raised")
    end

    it "logs feedback that can't be sent, apprentice and loss feedback alike" do
      gem = coolhand_gem
      gem.define_singleton_method(:feedback_service) { raise IOError, "down" }
      stub_const("Coolhand", gem)
      agent = described_class.new
      review = Squishling::Apprentice::Review.new(label: "Triage#call", call_id: "c", request_id: "c.1", model: "m",
        ruby: {}, match: true, error: nil)

      expect(agent.apprentice(review)).to be_nil
      answer_by_model("haiku" => { "priority" => 1 }, "sonnet" => { "priority" => "high" })
      expect(challenger { klass.call(text: "x", account_id: "a").priority }).to eq("high")
      described_class.drain(timeout: 5)
      # The apprentice's, the rejected reply's, and the loss's.
      expect(log.string.scan("Coolhand feedback was not sent (IOError)").size).to eq(3)
    end

    it "keeps experiments, squawk, and every call working without the coolhand gem" do
      hide_const("Coolhand")
      reports = []
      Squishling.config.squawk = ->(metadata:, **) { reports << metadata[:arm] }
      answer_by_model("haiku" => { "priority" => "low" })

      expect(challenger { klass.call(text: "x", account_id: "a").priority }).to eq("low")
      expect(reports).to eq([:challenger])
    end
  end

  describe "raise_errors: true" do
    def strict!
      Squishling.config.outer_loop_agent = { type: :coolhand, raise_errors: true }
    end

    # Replaces Coolhand.with_context, keeping every keyword the full gem takes (so the feature check still passes).
    def with_context(&)
      Coolhand.define_singleton_method(:with_context) do |client_unique_id: nil, experiment_key: nil, arm: nil,
                                                         fingerprint: nil, **, &block|
        [client_unique_id, experiment_key, arm, fingerprint] # the gem's keywords
        yield(block)
      end
    end

    it "is declared as a Hash with type:, and checked when assigned" do
      stub_const("Coolhand", coolhand_gem)

      strict!

      expect(Squishling.config.outer_loop_agent).to eq(type: :coolhand, raise_errors: true)
      expect { Squishling.config.outer_loop_agent = { type: :tracer } }
        .to raise_error(Squishling::ConfigurationError, /needs type: one of :coolhand, got :tracer/)
      expect { Squishling.config.outer_loop_agent = { type: :coolhand, verbose: true } }
        .to raise_error(Squishling::ConfigurationError, /:coolhand doesn't take verbose/)
      expect { Squishling.config.outer_loop_agent = { type: :coolhand, raise_errors: "yes" } }
        .to raise_error(Squishling::ConfigurationError, /raise_errors: must be true or false/)
      expect { Squishling.config.outer_loop_agent = { 1 => true } }
        .to raise_error(Squishling::ConfigurationError, /needs Symbol or String keys/)
    end

    it "refuses, when assigned, a gem that can't do everything Squishling sends it" do
      stub_const("Coolhand", coolhand_gem(tags: false, service: false))
      settings.api_key = nil

      expect { strict! }.to raise_error(Squishling::ConfigurationError) do |error|
        expect(error.message).to include("Coolhand configured and enabled", "experiment tags on logs",
          "experiment events")
        expect(error.message).not_to include("feedback (Coolhand.feedback_service)")
      end
      expect { Squishling.config.outer_loop_agent = :coolhand }.not_to raise_error # off: it skips what it can't do
    end

    it "checks the gem once, when assigned, so turning Coolhand off later doesn't fail calls" do
      stub_const("Coolhand", coolhand_gem)
      strict!
      settings.enabled = false
      answer_by_model("haiku" => { "priority" => "low" })

      expect(challenger { klass.call(text: "x", account_id: "a").priority }).to eq("low")
    end

    it "raises what it would otherwise log, during a call" do
      stub_const("Coolhand", coolhand_gem)
      strict!
      with_context { |_| raise ArgumentError, "unknown keyword: :fingerprint" }
      answer_by_model("haiku" => { "priority" => "low" })

      expect { challenger { klass.call(text: "x", account_id: "a") } }
        .to raise_error(ArgumentError, "unknown keyword: :fingerprint")

      with_context { |_| nil }
      expect { challenger { klass.call(text: "x", account_id: "a") } }
        .to raise_error(Squishling::ConfigurationError, /with_context didn't run the request/)
    end

    it "keeps the request's own error over the gem's" do
      stub_const("Coolhand", coolhand_gem)
      strict!
      with_context do |block|
        block.call
      ensure
        raise IOError, "log queue closed"
      end
      answer_by_model("haiku" => Squishling::ConfigurationError.new("bad key"))

      expect { challenger { klass.call(text: "x", account_id: "a") } }
        .to raise_error(Squishling::ConfigurationError, "bad key")
    end

    it "raises for an experiment key Coolhand can't take" do
      stub_const("Coolhand", coolhand_gem)
      strict!
      calc = stub_const("Ns::Calc", Class.new do
        include Squishling

        squishling model: "sonnet"
        purpose "Add."
        squish(:+) { string :priority }

        squish_experiment :haiku, on: :+ do
          hypothesis "x", lowers: :cost
          window ends_at: "2999-01-01"
          challenger traffic_percent: 50, model: "haiku"
        end
      end)
      answer_by_model("haiku" => { "priority" => "low" })

      expect { Squishling::Experiment.forcing(calc, :haiku, :challenger) { calc.new + 1 } }
        .to raise_error(Squishling::ConfigurationError, %r{can't take the experiment key "Ns::Calc#\+/haiku"})
    end

    it "raises feedback that fails on the call's thread, and logs as an error what fails on the worker" do
      gem = coolhand_gem
      service = Object.new.tap do |object|
        object.define_singleton_method(:create_feedback) do |_|
          raise IOError, "down"
        end
      end
      gem.define_singleton_method(:feedback_service) { service }
      stub_const("Coolhand", gem)
      strict!
      review = Squishling::Apprentice::Review.new(label: "Triage#call", call_id: "c", request_id: "c.1", model: "m",
        ruby: {}, match: true, error: nil)

      expect { described_class.new(raise_errors: true).apprentice(review) }.to raise_error(IOError, "down")

      answer_by_model("haiku" => { "priority" => 1 }, "sonnet" => { "priority" => "high" })
      expect(challenger { klass.call(text: "x", account_id: "a").priority }).to eq("high")
      described_class.drain(timeout: 5)
      expect(log.string).to include("ERROR -- : [Squishling] Coolhand feedback was not sent (IOError)")
    end
  end
end
