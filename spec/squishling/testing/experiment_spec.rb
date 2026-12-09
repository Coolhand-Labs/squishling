# frozen_string_literal: true

require "squishling/testing"

RSpec.describe "Squishling::Testing with experiments" do
  include Squishling::Testing::RSpec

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
        hypothesis "Haiku is enough", lowers: :cost, holds: :feedback
        window ends_at: "2999-01-01"
        challenger traffic_percent: 99.99, model: "haiku"
      end
    end
  end

  # The one item of a list that should hold exactly one.
  def sole(list)
    expect(list.size).to eq(1)
    list.first
  end

  it "gives every call the champion, whatever the experiment's share" do
    llm = fake_squishling { |script| script.step.reply(priority: "high") }

    expect(klass.call(text: "x").priority).to eq("high")
    expect(sole(llm.requests).arm).to be_nil
  end

  it "puts the block's calls on the challenger with with_challenger, scripted by arm" do
    llm = fake_squishling do |script|
      script.step(arm: :challenger).reply(priority: "low")
      script.step.reply(priority: "high")
    end

    answer = with_challenger(klass, :haiku) { klass.call(text: "x").priority }

    expect(answer).to eq("low")
    request = sole(llm.requests_for(arm: :challenger))
    expect(request.model).to eq("haiku")
    expect(llm.requests_for(arm: :champion)).to be_empty
  end

  it "refuses an arm that isn't one" do
    expect { fake_squishling { |script| script.step(arm: :challanger) } }
      .to raise_error(Squishling::Testing::SetupError, /takes :champion or :challenger, got :challanger/)
  end

  it "tags the champion's requests with with_champion" do
    llm = fake_squishling { |script| script.step(arm: :champion).reply(priority: "high") }

    with_champion(klass, :haiku) { klass.call(text: "x") }

    expect(sole(llm.requests_for(arm: :champion)).model).to eq("sonnet")
  end

  it "refuses an experiment the class doesn't declare" do
    expect { with_challenger(klass, :opus) { nil } }
      .to raise_error(Squishling::Testing::SetupError, /Triage has no experiment :opus \(it declares :haiku\)/)
    expect { with_challenger(Class.new, :opus) { nil } }
      .to raise_error(Squishling::Testing::SetupError, /declares none/)
  end

  it "passes exposures and endings on to the app's outer-loop agent" do
    seen = []
    app_agent = Object.new
    app_agent.define_singleton_method(:around) { |_call, &block| block.call }
    app_agent.define_singleton_method(:experiment) { |exposure| seen << exposure.arm }
    app_agent.define_singleton_method(:experiment_ended) { |ending| seen << ending.name }
    Squishling.config.outer_loop_agent = app_agent
    fake_squishling { |script| script.step.reply(priority: "low") }

    with_challenger(klass, :haiku) { klass.call(text: "x") }
    Squishling::OuterLoopAgent.experiment_ended(
      Squishling::OuterLoopAgent::ExperimentEnd.new(experiment: "Triage#call/haiku", name: :haiku, label: "Triage#call",
        fingerprint: "f", ends_at: Time.now, noticed_at: Time.now)
    )

    expect(seen).to eq(%i[challenger haiku])
  end

  it "passes the question of whether an experiment still runs on to the app's outer-loop agent" do
    app_agent = Object.new
    app_agent.define_singleton_method(:around) { |_call, &block| block.call }
    app_agent.define_singleton_method(:experiment_running?) { |key, _fingerprint| key.end_with?("/live") }
    wrapper = Squishling::Testing::OuterLoopAgent.new(app_agent)

    expect(wrapper.experiment_running?("Triage#call/live", "f")).to be(true)
    expect(wrapper.experiment_running?("Triage#call/haiku", "f")).to be(false)
    expect(Squishling::Testing::OuterLoopAgent.new(Object.new).experiment_running?("k", "f")).to be(true)
  end

  it "puts experiments back on with Testing.reset!" do
    fake_squishling
    Squishling::Testing.reset!

    expect(Squishling.config.experiments_enabled).to be(true)
  end
end
