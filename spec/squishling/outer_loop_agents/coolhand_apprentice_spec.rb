# frozen_string_literal: true

require "logger"
require "squishling/testing"

RSpec.describe Squishling::OuterLoopAgents::Coolhand do
  include Squishling::Testing::RSpec

  let(:declared) { [] }
  let(:feedback) { [] }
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

  # The coolhand gem with client ids, experiment tags, and feedback.
  def coolhand_gem
    log = declared
    sent = feedback
    config = settings
    feedback_service = Object.new.tap do |object|
      object.define_singleton_method(:create_feedback) { |hash| sent << hash }
    end
    Module.new do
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
      reports = []
      Squishling.config.outer_loop_agent = described_class.new(raise_errors: true)
      odd = Class.new(klass) { def self.to_s = "Ticket Triage" }
      odd.squishling(apprentice_mode: { report: ->(error:, **) { reports << error } })
      fake_squishling { |script| script.apprentice.reply(priority: "low") }

      expect(odd.call(text: "site down").priority).to eq("high")
      expect(reports.size).to eq(1)
      expect(reports.first).to be_a(Squishling::ConfigurationError)
      expect(reports.first.message).to include("Coolhand can't take the experiment key")
    end
  end
end
