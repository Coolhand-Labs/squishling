# frozen_string_literal: true

require "logger"
require "squishling/testing"

RSpec.describe Squishling::OuterLoopAgents::Coolhand do
  include Squishling::Testing::RSpec

  let(:declared) { [] }
  let(:feedback) { [] }
  let(:service_calls) { [] }
  let(:settings) { Struct.new(:api_key, :enabled).new("key", true) }
  let(:klass) do
    Class.new do
      include Squishling

      squishling model: "claude-haiku-4-5", apprentice_mode: true
      purpose "Triage the ticket."
      output_schema do
        string :priority
      end

      def self.to_s = "TicketTriage"

      def call(text:)
        { priority: text.include?("down") ? "high" : "low" }
      end
    end
  end
  let(:fingerprint) { klass.squishling_definition(:call).apprentice_tags[:fingerprint] }

  # The coolhand gem with client ids, experiment tags, and feedback, and (service: true) an experiment_service that
  # records what it is sent.
  def coolhand_gem(service: false)
    log = declared
    sent = feedback
    calls = service_calls
    config = settings
    feedback_service = Object.new.tap do |object|
      object.define_singleton_method(:create_feedback) { |hash| sent << hash }
    end
    experiment_service = Object.new.tap do |object|
      %i[register expose ended].each do |name|
        object.define_singleton_method(name) { |payload| calls << [name, payload] }
      end
    end
    Module.new do
      define_singleton_method(:experiment_service) { experiment_service } if service
      define_singleton_method(:with_context) do |client_unique_id: nil, experiment_key: nil, arm: nil, fingerprint: nil,
                                                 workload: nil, **, &block|
        log << { client_unique_id:, experiment_key:, arm:, fingerprint:, workload: }.compact
        block.call
      end
      define_singleton_method(:configuration) { config }
      define_singleton_method(:feedback_service) { feedback_service }
    end
  end

  before do
    stub_const("Coolhand", coolhand_gem)
    Squishling.config.outer_loop_agent = :coolhand
  end

  describe "apprentice mode's tags on each log" do
    it "tags an apprentice request with its experiment key, arm, and fingerprint, and keeps the description" do
      klass.squish_when { |text:| text.start_with?("?") }
      fake_squishling do |script|
        script.apprentice.reply(priority: "high")
        script.step(:any).reply(priority: "low")
      end

      Squishling.with_call_id("shadowed") { klass.call(text: "site down") }
      Squishling.with_call_id("served") { klass.call(text: "? served by the LLM") }

      shadow, served = declared
      expect(shadow).to include(client_unique_id: "shadowed.1", experiment_key: "TicketTriage#call:apprentice",
        arm: "apprentice", fingerprint:)
      expect(shadow.dig(:workload, :description)).to eq("TicketTriage#call (apprentice)")
      expect(served).to include(client_unique_id: "served.1")
      expect(served).not_to include(:experiment_key, :arm, :fingerprint)
      expect(served.dig(:workload, :description)).to eq("TicketTriage#call")
    end

    it "leaves an apprentice request untagged when Coolhand can't take its key, and warns once" do
      log = StringIO.new
      Squishling.config.logger = Logger.new(log)
      odd = Class.new(klass) { def self.to_s = "Ticket Triage" }
      fake_squishling { |script| script.apprentice.reply(priority: "high") }

      2.times { odd.call(text: "site down") }

      expect(declared.map(&:keys).flatten).not_to include(:experiment_key)
      expect(log.string.scan("Coolhand can't take the experiment key").size).to eq(1)
    end

    it "ends only that shadow run, never the call, when raise_errors: refuses the key" do
      stub_const("Coolhand", coolhand_gem(service: true))
      log = StringIO.new
      Squishling.config.logger = Logger.new(log)
      reports = []
      Squishling.config.outer_loop_agent = described_class.new(raise_errors: true)
      odd = Class.new(klass) { def self.to_s = "Ticket Triage" }
      odd.squishling(apprentice_mode: { report: ->(error:, **) { reports << error } })
      fake_squishling { |script| script.apprentice.reply(priority: "low") }

      expect(odd.call(text: "site down").priority).to eq("high")
      expect(reports.size).to eq(1)
      expect(reports.first).to be_a(Squishling::ConfigurationError)
      expect(reports.first.message).to include("Coolhand can't take the experiment key")
      expect(service_calls).to be_empty
      expect(log.string).not_to include("still runs")
    end
  end

  describe "apprentice mode's paired exposures" do
    before { stub_const("Coolhand", coolhand_gem(service: true)) }

    let(:usage) { { input_tokens: 120, output_tokens: 8 } }

    def reply(**answer)
      Squishling::Testing::Reply.new(answer, model: "claude-haiku-4-5", usage:)
    end

    def exposures = service_calls.filter_map { |name, payload| payload if name == :expose }
    def registrations = service_calls.filter_map { |name, payload| payload if name == :register }

    it "registers the shadow test once, and sends a paired exposure for each shadow run" do
      fake_squishling { |script| script.apprentice.reply(reply(priority: "high"), reply(priority: "low")) }

      Squishling.with_call_id("first") { klass.call(text: "site down") }
      Squishling.with_call_id("second") { klass.call(text: "site down") }

      expect(service_calls.map(&:first)).to eq(%i[register expose expose])
      registration = registrations.first
      expect(registration.except(:sent_at, :window)).to eq(
        type: "experiment.registered", traffic_mode: "shadow", experiment_key: "TicketTriage#call:apprentice",
        name: "apprentice", workload: "TicketTriage#call", fingerprint:,
        baseline: { type: "code", label: "TicketTriage#call" },
        challenger: { changed: ["model"], settings: { "model" => "claude-haiku-4-5" } },
        squishling_version: Squishling::VERSION
      )
      expect(registration[:window].keys).to eq([:starts_at])
      expect(registration[:window][:starts_at]).to match(/\A\d{4}-\d\d-\d\dT[\d:.]+Z\z/)
      expect(registration.keys).not_to include(:hypothesis, :traffic_percent, :unit)

      matched, mismatched = exposures
      expect(matched.except(:occurred_at, :facts)).to eq(
        type: "experiment.exposure", experiment_key: "TicketTriage#call:apprentice", fingerprint:, arm: "apprentice",
        unit_bucket: nil, traffic_percent: nil, call_id: "first", request_ids: ["first.1"],
        accepted_request_id: "first.1", baseline_output: { "priority" => "high" }
      )
      expect(matched[:facts].except(:latency_ms, :baseline_latency_ms)).to eq(
        match: true, error: nil, tokens: { input: 120, output: 8, cache_read: 0, cache_write: 0 }, attempts: 1
      )
      expect(matched[:facts][:latency_ms]).to be_a(Integer)
      expect(matched[:facts][:baseline_latency_ms]).to be_a(Integer)
      expect(matched[:facts]).not_to have_key(:outcome)
      expect(mismatched).to include(call_id: "second", baseline_output: { "priority" => "high" })
      expect(mismatched[:facts]).to include(match: false)
      expect(mismatched.to_s).not_to include('"low"')
    end

    it "sends the apprentice's goal: with the shadow registration, never with an exposure" do
      goal = "Replace Ruby receipt matching only if it is as accurate on receipts over $500."
      klass.squishling(apprentice_mode: { goal: })
      fake_squishling { |script| script.apprentice.reply(reply(priority: "high")) }

      klass.call(text: "site down")

      expect(registrations.first).to include(traffic_mode: "shadow", fingerprint:, goal:)
      expect(exposures.first).not_to have_key(:goal)
    end

    it "keeps sending today's feedback beside the exposure" do
      fake_squishling { |script| script.apprentice.reply(reply(priority: "high"), reply(priority: "low")) }

      Squishling.with_call_id("first") { klass.call(text: "site down") }
      Squishling.with_call_id("second") { klass.call(text: "site down") }

      expect(feedback.map { |entry| entry.slice(:client_unique_id, :sentiment, :revised_output) }).to eq([
        { client_unique_id: "first.1", sentiment: "like" },
        { client_unique_id: "second.1", sentiment: "dislike", revised_output: '{"priority":"high"}' }
      ])
    end

    it "sends the outcome when the class declares key:" do
      klass.squishling(apprentice_mode: { key: lambda(&:priority) })
      fake_squishling { |script| script.apprentice.reply(reply(priority: "low")) }

      klass.call(text: "site down")

      expect(exposures.first[:facts]).to include(match: false, outcome: "different")
    end

    it "reports a failed shadow run too, with no match" do
      klass.squishling(apprentice_mode: { key: lambda(&:priority) })
      fake_squishling { |script| script.apprentice.fail(:server_error) }

      Squishling.with_call_id("failed") { expect(klass.call(text: "site down").priority).to eq("high") }

      exposure = exposures.first
      expect(exposure).to include(call_id: "failed", request_ids: ["failed.1"], accepted_request_id: nil,
        baseline_output: { "priority" => "high" })
      expect(exposure[:facts]).to include(match: nil, outcome: "apprentice_error", error: "Squishling::LLMError",
        attempts: 1)
      expect(exposure[:facts]).to include(tokens: { input: 0, output: 0, cache_read: 0, cache_write: 0 })
      expect(feedback).to be_empty
    end

    it "reports a shadow run that failed before its first request, under a call id of its own" do
      klass.squishling(apprentice_mode: { when: ->(**) { raise KeyError, "no flag" } })
      forbid_provider_calls!

      expect(klass.call(text: "site down").priority).to eq("high")

      exposure = exposures.first
      expect(exposure).to include(request_ids: [], accepted_request_id: nil)
      expect(exposure[:call_id]).to match(/\A\h{8}-\h{4}-/)
      expect(exposure[:facts]).to include(match: nil, error: "KeyError", attempts: 0, latency_ms: nil)
      expect(exposure[:facts].keys).not_to include(:tokens, :outcome)
    end

    it "leaves out a hardened result over 64KB, and says so" do
      klass.class_eval { def call(text:) = { priority: text * 70_000 } }
      fake_squishling { |script| script.apprentice.reply(reply(priority: "low")) }

      klass.call(text: "x")

      exposure = exposures.first
      expect(exposure).to include(baseline_output_truncated: true)
      expect(exposure).not_to have_key(:baseline_output)
      expect(exposure[:facts]).to include(match: false)
    end

    it "keeps the hardened result in the process with report_baseline_output: false" do
      klass.squishling(apprentice_mode: { report_baseline_output: false })
      fake_squishling { |script| script.apprentice.reply(reply(priority: "low")) }

      klass.call(text: "site down")

      expect(exposures.first.keys).not_to include(:baseline_output, :baseline_output_truncated)
      expect(exposures.first[:facts]).to include(match: false)
      expect(feedback.first).to include(sentiment: "dislike")
      expect(feedback.first).not_to have_key(:revised_output)
    end

    it "sends nothing for a call when: skips" do
      klass.squishling(apprentice_mode: { when: ->(text:) { text.start_with?("shadow") } })
      forbid_provider_calls!

      klass.call(text: "site down")

      expect(service_calls).to be_empty
      expect(feedback).to be_empty
    end

    it "registers again when the apprentice's configuration changes" do
      fake_squishling { |script| script.apprentice.reply(reply(priority: "high"), reply(priority: "high")) }

      klass.call(text: "site down")
      klass.squishling(model: "claude-sonnet-5-5")
      klass.call(text: "site down")

      expect(registrations.map { |payload| payload[:challenger][:settings] }).to eq(
        [{ "model" => "claude-haiku-4-5" }, { "model" => "claude-sonnet-5-5" }]
      )
      expect(registrations.map { |payload| payload[:fingerprint] }.uniq.size).to eq(2)
    end

    it "sends only the feedback with a gem that has no experiment_service" do
      stub_const("Coolhand", coolhand_gem)
      fake_squishling { |script| script.apprentice.reply(reply(priority: "high")) }

      klass.call(text: "site down")

      expect(service_calls).to be_empty
      expect(feedback.first).to include(sentiment: "like")
    end

    it "logs, never raises, when the experiment service fails" do
      log = StringIO.new
      Squishling.config.logger = Logger.new(log)
      Coolhand.experiment_service.define_singleton_method(:expose) { |_payload| raise IOError, "queue full" }
      fake_squishling { |script| script.apprentice.reply(reply(priority: "high")) }

      expect(klass.call(text: "site down").priority).to eq("high")
      expect(log.string).to include("Coolhand experiment data was not sent (IOError)")
      expect(feedback.first).to include(sentiment: "like")
    end

    it "keeps the hardened result in the process with config.apprentice_report_baseline_output = false" do
      Squishling.configure { |c| c.apprentice_report_baseline_output = false }
      fake_squishling { |script| script.apprentice.reply(priority: "low") }

      klass.call(text: "site down")

      expect(exposures.first).not_to include(:baseline_output, :baseline_output_truncated)
      expect(exposures.first[:facts]).to include(match: false)
      expect(feedback.first).to include(sentiment: "dislike")
      expect(feedback.first).not_to include(:revised_output)
    end

    it "shares a class's hardened result again when it declares report_baseline_output: true over the config" do
      Squishling.configure { |c| c.apprentice_report_baseline_output = false }
      klass.squishling(apprentice_mode: { report_baseline_output: true })
      fake_squishling { |script| script.apprentice.reply(priority: "low") }

      klass.call(text: "site down")

      expect(exposures.first[:baseline_output]).to eq("priority" => "high")
      expect(feedback.first[:revised_output]).to eq(JSON.generate("priority" => "high"))
    end

    it "sends nothing for a key Coolhand can't take, and warns once" do
      log = StringIO.new
      Squishling.config.logger = Logger.new(log)
      odd = Class.new(klass) { def self.to_s = "Ticket Triage" }
      fake_squishling { |script| script.apprentice.reply(priority: "high") }

      2.times { odd.call(text: "site down") }

      expect(service_calls).to be_empty
      expect(feedback.size).to eq(2)
      expect(log.string.scan("Coolhand can't take the experiment key").size).to eq(1)
    end

    it "sends nothing when the apprentice's fingerprint couldn't be built" do
      klass.squishling(params: { temperature: Float::NAN }) # JSON can't digest it
      forbid_provider_calls!

      expect(klass.call(text: "site down").priority).to eq("high")
      expect(service_calls).to be_empty
      expect(feedback).to be_empty
    end

    it "counts every request of a shadow run that escalated, and names the accepted one" do
      klass.squishling(escalation: ["claude-haiku-4-5", "claude-sonnet-4-5"])
      fake_squishling do |script|
        script.apprentice("claude-haiku-4-5").fail(:server_error)
        script.apprentice("claude-sonnet-4-5").reply(reply(priority: "high"))
      end

      Squishling.with_call_id("escalated") { klass.call(text: "site down") }

      exposure = exposures.first
      expect(exposure).to include(request_ids: ["escalated.1", "escalated.2"], accepted_request_id: "escalated.2")
      expect(exposure[:facts]).to include(match: true, attempts: 2, error: nil)
      expect(registrations.first[:challenger][:changed]).to eq(["escalation"])
    end
  end
end
