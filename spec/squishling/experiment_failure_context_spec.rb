# frozen_string_literal: true

require "logger"
require "squishling/testing"

# A challenger's failure_context: setting (see FailureContext and docs/experiments.md): the challenger arm tells the LLM
# why the hardened path failed it (or doesn't) whatever the class and config say, and the champion keeps doing as they
# say.
RSpec.describe "Squishling experiments with a challenger failure_context" do
  include Squishling::Testing::RSpec

  let(:agent) do
    Class.new do
      attr_reader :exposures

      def initialize = @exposures = []
      def around(_call) = yield
      def experiment(exposure) = @exposures << exposure
    end.new
  end

  before do
    Squishling.configure do |config|
      config.outer_loop_agent = agent
      config.logger = Logger.new(StringIO.new)
    end
  end

  # A parser whose hardened path returns a hash the schema rejects (both_paths hands it to the LLM), with the class's
  # own declarations (squish_failure_context, a guard) before its experiment, whose challenger is given.
  def parser_with(**challenger, &declarations)
    Class.new do
      include Squishling

      def self.to_s = "Parser"
      squishling model: "sonnet"
      purpose "Parse the record into its fields."
      output_schema { string :name, description: "Whose record it is." }
      squish_validate(both_paths: true)
      def call(record:) = { nope: record }

      class_eval(&declarations) if declarations

      squish_experiment :draft_test do
        hypothesis "The draft misleads more than it helps", raises: :feedback
        window ends_at: "2999-01-01"
        challenger(traffic_percent: 10, **challenger)
      end
    end
  end

  def told(request) = request.hardened_failure_messages

  def sole(list)
    expect(list.size).to eq(1)
    list.first
  end

  describe "on a hardened return that both_paths rejects" do
    it "sends nothing on the challenger, and still sends it on the champion, when it is off for the challenger" do
      klass = parser_with(failure_context: false)
      llm = fake_squishling { |script| script.step.reply(name: "Ada") }

      with_challenger(klass, :draft_test) { klass.call(record: "Ada") }
      with_champion(klass, :draft_test) { klass.call(record: "Ada") }

      challenger, champion = llm.requests
      expect(told(challenger)).to be_nil
      expect(challenger.hardened_failure_result).to be_nil
      expect(told(champion)).to be_a(Array)
      expect(champion.hardened_failure_result).to eq("nope" => "Ada")
    end

    it "sends it on the challenger, and nothing on the champion, when the class turns it off" do
      klass = parser_with(failure_context: true) { squish_failure_context false }
      llm = fake_squishling { |script| script.step.reply(name: "Ada") }

      with_challenger(klass, :draft_test) { klass.call(record: "Ada") }
      with_champion(klass, :draft_test) { klass.call(record: "Ada") }

      challenger, champion = llm.requests
      expect(told(challenger)).to be_a(Array)
      expect(challenger.hardened_failure_result).to eq("nope" => "Ada")
      expect(told(champion)).to be_nil
      expect(sole(agent.exposures).arm).to eq(:challenger) # the champion's call is no exposure
    end

    it "wins over config.failure_context, which still decides for the champion" do
      Squishling.config.failure_context = false
      klass = parser_with(failure_context: true)
      llm = fake_squishling { |script| script.step.reply(name: "Ada") }

      with_challenger(klass, :draft_test) { klass.call(record: "Ada") }
      with_champion(klass, :draft_test) { klass.call(record: "Ada") }

      challenger, champion = llm.requests
      expect(told(challenger)).to be_a(Array)
      expect(told(champion)).to be_nil
      expect(sole(agent.exposures).arm).to eq(:challenger)
    end

    it "wins over a class that turns it on, and a subclass inherits both" do
      klass = parser_with(failure_context: false) { squish_failure_context true }
      llm = fake_squishling { |script| script.step.reply(name: "Ada") }

      subclass = Class.new(klass)

      with_challenger(klass, :draft_test) { klass.call(record: "Ada") }
      with_challenger(subclass, :draft_test) { subclass.call(record: "Ada") }

      expect(llm.requests.map { |request| told(request) }).to all(be_nil)
    end
  end

  describe "on a call a built-in guard routes" do
    # A built-in guard, over a hardened path that would return a valid result.
    let(:guard) do
      proc do
        squish_when Squishling::Guards.unrecognized_lines(:record, known: [/\AName: /])
        def call(record:) = { name: record }
      end
    end

    it "drops the guard's line on the challenger when turned off, and keeps it on the champion" do
      klass = parser_with(failure_context: false, &guard)
      llm = fake_squishling { |script| script.step.reply(name: "Ada") }

      with_challenger(klass, :draft_test) { klass.call(record: "secret line") }
      with_champion(klass, :draft_test) { klass.call(record: "secret line") }

      challenger, champion = llm.requests
      expect(told(challenger)).to be_nil
      expect(told(champion).join).to include("record")
    end

    it "adds the guard's line on the challenger when the class turns it off" do
      declarations = guard
      klass = parser_with(failure_context: true) do
        class_eval(&declarations)
        squish_failure_context false
      end
      llm = fake_squishling { |script| script.step.reply(name: "Ada") }

      with_challenger(klass, :draft_test) { klass.call(record: "secret line") }
      with_champion(klass, :draft_test) { klass.call(record: "secret line") }

      challenger, champion = llm.requests
      expect(told(challenger).join).to include("record")
      expect(told(champion)).to be_nil
      expect(sole(agent.exposures).arm).to eq(:challenger)
    end

    it "is no exposure when the challenger sends the guard's line the champion sends anyway" do
      klass = parser_with(failure_context: true, &guard)
      llm = fake_squishling { |script| script.step.reply(name: "Ada") }

      with_challenger(klass, :draft_test) { klass.call(record: "secret line") }

      expect(told(sole(llm.requests)).join).to include("record")
      expect(agent.exposures).to be_empty
    end
  end

  describe "when the challenger fails" do
    it "lets the champion answer, with the failure context the class and config give it, and reports the revert" do
      klass = parser_with(failure_context: false)
      llm = fake_squishling do |script|
        script.step(arm: :challenger).fail(:server_error)
        script.step(arm: :champion).reply(name: "Ada")
      end

      result = with_challenger(klass, :draft_test) { klass.call(record: "Ada") }

      expect(result.name).to eq("Ada")
      challenger, champion = llm.requests
      expect(told(challenger)).to be_nil
      expect(told(champion)).to be_a(Array)
      expect(champion.hardened_failure_result).to eq("nope" => "Ada")
      exposure = sole(agent.exposures)
      expect(exposure.facts.reverted).to be(true)
      expect(exposure.arm).to eq(:challenger)
    end
  end

  describe "a method that calls itself" do
    # A class that sends the failure context, whose method calls itself once before its rejected return.
    let(:recursing) do
      proc do
        squish_failure_context true
        def call(record:, depth: 0) = depth.zero? ? call(record:, depth: 1) : { nope: record }
      end
    end

    it "follows the challenger's arm on every request, and is one exposure" do
      klass = parser_with(failure_context: false, &recursing)
      llm = fake_squishling { |script| script.step.reply(name: "Ada") }

      with_challenger(klass, :draft_test) { klass.call(record: "Ada") }

      expect(llm.requests).not_to be_empty
      expect(llm.requests.map { |request| told(request) }).to all(be_nil)
      expect(sole(agent.exposures).arm).to eq(:challenger)
    end

    it "follows the champion's on every request, and reports nothing" do
      klass = parser_with(failure_context: false, &recursing)
      llm = fake_squishling { |script| script.step.reply(name: "Ada") }

      with_champion(klass, :draft_test) { klass.call(record: "Ada") }

      expect(llm.requests).not_to be_empty
      expect(llm.requests.map { |request| told(request) }).to all(be_a(Array))
      expect(agent.exposures).to be_empty
    end
  end

  describe "the challenger's own implementation:" do
    it "is held to the challenger's setting when the method's own body is fine" do
      klass = Class.new do
        include Squishling

        purpose "Parse the record."
        output_schema { string :name }
        squish_validate(both_paths: true)
        def self.to_s = "Parser"
        def call(record:) = { name: record }
        def draft(record:) = { nope: record }

        squish_experiment :draft_test do
          hypothesis "The draft misleads more than it helps", raises: :feedback
          window ends_at: "2999-01-01"
          challenger traffic_percent: 10, implementation: :draft, failure_context: false
        end
      end
      llm = fake_squishling { |script| script.step.reply(name: "Ada") }

      with_champion(klass, :draft_test) { klass.call(record: "Ada") }
      expect(llm.requests).to be_empty

      with_challenger(klass, :draft_test) { klass.call(record: "Ada") }
      expect(told(sole(llm.requests))).to be_nil
    end
  end

  describe "as a difference between the arms" do
    def experiment_of(**challenger) = parser_with(**challenger).squishling_experiment(:call)

    it "lists it in the challenger's summary, as declared" do
      expect(experiment_of(failure_context: false).challenger_summary)
        .to eq(changed: ["failure_context"], settings: { "failure_context" => false })
      expect(experiment_of(failure_context: true, params: { temperature: 0.2 }).challenger_summary)
        .to eq(changed: %w[failure_context params],
          settings: { "params" => { "temperature" => 0.2 }, "failure_context" => true })
    end

    it "is part of the fingerprint: another value, or none, is another treatment" do
      off = experiment_of(failure_context: false).fingerprint
      on = experiment_of(failure_context: true).fingerprint

      expect(off).not_to eq(on)
      expect(experiment_of(failure_context: false, model: "haiku").fingerprint).not_to eq(off)
      expect(experiment_of(failure_context: false).fingerprint).to eq(off)
    end

    it "makes the challenger change something by itself" do
      expect(experiment_of(failure_context: false).challenger.settings_changed?).to be(true)
    end

    it "tells the outer-loop agent about a call whose failure context the setting changed, and only that call" do
      klass = parser_with(failure_context: false) do
        def call(record:) = record == "ok" ? { name: record } : { nope: record }
      end
      fake_squishling { |script| script.step.reply(name: "Ada") }

      with_challenger(klass, :draft_test) { klass.call(record: "ok") } # the hardened path answers: nothing to tell
      expect(agent.exposures).to be_empty

      with_challenger(klass, :draft_test) { klass.call(record: "bad") }
      exposure = sole(agent.exposures)
      expect(exposure.arm).to eq(:challenger)
      expect(exposure.challenger).to eq(changed: ["failure_context"], settings: { "failure_context" => false })
    end

    it "is no exposure when the LLM answers a call that has no failure to tell (squish!)" do
      klass = parser_with(failure_context: false) { def call(**) = squish! }
      llm = fake_squishling { |script| script.step.reply(name: "Ada") }

      with_challenger(klass, :draft_test) { klass.call(record: "Ada") }

      expect(llm.requests.size).to eq(1)
      expect(agent.exposures).to be_empty
    end

    it "is no exposure when it is off for the class too" do
      klass = parser_with(failure_context: false) { squish_failure_context false }
      llm = fake_squishling { |script| script.step.reply(name: "Ada") }

      with_challenger(klass, :draft_test) { klass.call(record: "Ada") }

      expect(told(sole(llm.requests))).to be_nil
      expect(agent.exposures).to be_empty
    end

    it "is no exposure when the setting is the one the champion has anyway" do
      klass = parser_with(failure_context: true)
      fake_squishling { |script| script.step.reply(name: "Ada") }

      with_challenger(klass, :draft_test) { klass.call(record: "Ada") }

      expect(agent.exposures).to be_empty
    end

    it "is exposed for a built-in guard's line the challenger withholds, but not for a block guard, which has none" do
      guarded = parser_with(failure_context: false) do
        squish_when Squishling::Guards.unrecognized_lines(:record, known: [/\AName: /])
        def call(record:) = { name: record }
      end
      blocked = parser_with(failure_context: false) do
        squish_when { |record:| record == "odd" }
        def call(record:) = { name: record }
      end
      fake_squishling { |script| script.step.reply(name: "Ada") }

      with_challenger(blocked, :draft_test) { blocked.call(record: "odd") }
      expect(agent.exposures).to be_empty

      with_challenger(guarded, :draft_test) { guarded.call(record: "odd") }
      expect(sole(agent.exposures).arm).to eq(:challenger)
    end

    it "isn't covered by a squish!'s own arguments: those replace the model, and failure_context: is moot without a " \
       "failure to tell" do
      klass = parser_with(failure_context: false, model: "haiku") { def call(**) = squish!(model: "opus") }
      fake_squishling { |script| script.step.reply(name: "Ada") }

      with_challenger(klass, :draft_test) { klass.call(record: "Ada") }

      expect(agent.exposures).to be_empty
    end

    it "still differs on a hardened failure next to a model: it can't be covered by a hand-off that carries one" do
      klass = parser_with(failure_context: false, model: "haiku")
      fake_squishling { |script| script.step.reply(name: "Ada") }

      with_challenger(klass, :draft_test) { klass.call(record: "Ada") }

      expect(sole(agent.exposures).challenger[:changed]).to eq(%w[failure_context model])
    end
  end

  describe "declaring" do
    it "refuses a value that isn't true or false, naming the key" do
      [nil, "no", :off, 0].each do |value|
        expect { parser_with(failure_context: value) }
          .to raise_error(Squishling::ConfigurationError, /challenger failure_context: must be true or false/)
      end
    end

    it "takes true and false" do
      expect { parser_with(failure_context: true) }.not_to raise_error
      expect { parser_with(failure_context: false) }.not_to raise_error
    end

    it "is checked by verify like the other challenger settings" do
      klass = parser_with(failure_context: false)

      expect(Squishling.verify([klass]).problems).to be_empty
    end
  end
end
