# frozen_string_literal: true

require "logger"

RSpec.describe "Squishling experiments" do
  # An outer-loop agent that records what it is told about experiments, and each request's Call.
  let(:agent) do
    Class.new do
      attr_reader :exposures, :endings, :calls

      def initialize
        @exposures = []
        @endings = []
        @calls = []
      end

      def around(call)
        @calls << call
        yield
      end

      def experiment(exposure) = @exposures << exposure
      def experiment_ended(ending) = @endings << ending
    end.new
  end
  let(:log) { StringIO.new }
  let(:haiku_only) do
    proc do
      hypothesis "Haiku is enough", lowers: :cost, holds: %i[feedback failures]
      window ends_at: "2999-01-01"
      challenger traffic_percent: 50, model: "haiku"
    end
  end

  before do
    Squishling.configure do |config|
      config.outer_loop_agent = agent
      config.logger = Logger.new(log)
    end
  end

  # The one item of a list that should hold exactly one.
  def sole(list)
    expect(list.size).to eq(1)
    list.first
  end

  # Answers by model: each request gets the reply its model maps to (an exception is raised).
  def answer_by_model(replies)
    stub_llm
    fake_adapter.responder = lambda do |request|
      replies.fetch(request.model) { raise "unexpected model #{request.model.inspect}" }
    end
  end

  def triage_class(&experiment)
    Class.new do
      include Squishling

      squishling model: "sonnet"
      purpose "Triage the ticket."
      output_schema do
        string :priority, description: "How urgent."
      end

      def self.to_s = "Triage"

      squish_experiment(:haiku, &experiment)
    end
  end

  describe "declaring" do
    it "builds the experiment, with a fingerprint of what the challenger changes" do
      klass = triage_class(&haiku_only)

      experiment = klass.squishling_experiment(:call)
      expect(experiment.name).to eq(:haiku)
      expect(experiment.hypothesis.to_h).to eq(text: "Haiku is enough", lowers: [:cost], raises: [],
        holds: %i[feedback failures])
      expect(experiment.ends_at).to eq(Time.utc(2999, 1, 1))
      expect(experiment.fingerprint).to match(/\A\h{12}\z/)
      expect(experiment.challenger_summary).to eq(changed: ["model"], settings: { "model" => "haiku" })
      expect(experiment.key("Triage#call")).to eq("Triage#call/haiku")
      expect(experiment).to be_frozen
    end

    it "keeps the fingerprint across a ramp, and changes it with the treatment" do
      fingerprint = lambda do |percent, model|
        triage_class do
          hypothesis "x", lowers: :cost
          window ends_at: "2999-01-01"
          challenger traffic_percent: percent, model:
        end.squishling_experiment(:call).fingerprint
      end

      expect(fingerprint.call(10, "haiku")).to eq(fingerprint.call(20, "haiku"))
      expect(fingerprint.call(10, "haiku")).not_to eq(fingerprint.call(10, "opus"))
    end

    # The experiment haiku_only declares, with goal: given (or left out when nil).
    def with_goal(goal)
      klass = Class.new do
        include Squishling

        squishling model: "sonnet"
        purpose "Triage the ticket."
        output_schema { string :priority }

        def self.to_s = "Triage"
      end
      klass.squish_experiment(:haiku, **{ goal: }.compact, &haiku_only)
      klass.squishling_experiment(:call)
    end

    it "keeps a goal: as stripped, frozen text, and has none without one" do
      experiment = with_goal("  Move triage to Haiku only if it misroutes no more tickets.\n")

      expect(experiment.goal).to eq("Move triage to Haiku only if it misroutes no more tickets.")
      expect(experiment.goal).to be_frozen
      expect(experiment.details("Triage#call")).to include(goal: experiment.goal)
      expect(with_goal(nil).goal).to be_nil
      expect(with_goal("x" * 2_000).goal.length).to eq(2_000)
      expect(with_goal("Caf\u00e9 receipts".b).goal).to eq("Café receipts") # binary bytes that are valid UTF-8
      expect(with_goal("Caf\u00e9".encode(Encoding::ISO_8859_1)).goal).to eq("Café")
      expect(with_goal("\u00A0Decide.\u3000").goal).to eq("Decide.")
    end

    it "leaves the goal out of the fingerprint, so editing it doesn't start a new test" do
      fingerprint = with_goal(nil).fingerprint

      expect(with_goal("Decide whether Haiku is enough").fingerprint).to eq(fingerprint)
      expect(with_goal("A different goal, reworded after the test started").fingerprint).to eq(fingerprint)
    end

    {
      "a goal: that isn't a String" => [:cheap, "Triage squish_experiment :haiku goal: must be a String, got :cheap"],
      "a blank goal:" => [" \n", "Triage squish_experiment :haiku goal: is blank; leave it out instead"],
      "a goal: of only Unicode spaces" => [
        "\u00A0\u3000", "Triage squish_experiment :haiku goal: is blank; leave it out instead"
      ],
      "a goal: over 2,000 characters" => [
        "x" * 2_001, "Triage squish_experiment :haiku goal: must be at most 2000 characters, got 2001"
      ],
      "a goal: that isn't valid text" => [
        (+"\xFF").force_encoding(Encoding::UTF_8), "Triage squish_experiment :haiku goal: must be valid text"
      ]
    }.each do |what, (goal, message)|
      it "refuses #{what} when the class loads" do
        expect { with_goal(goal) }.to raise_error(Squishling::ConfigurationError, message)
      end
    end

    it "is inherited by subclasses" do
      klass = triage_class(&haiku_only)

      expect(Class.new(klass).squishling_experiment(:call).name).to eq(:haiku)
    end

    # The window's ends_at: as the experiment resolved it, for a value given as ends_at:.
    def ends_at_for(value)
      triage_class do
        hypothesis "x", lowers: :cost
        window ends_at: value
        challenger traffic_percent: 5, model: "haiku"
      end.squishling_experiment(:call).ends_at
    end

    it "reads dates in UTC, keeps an offset, and takes a Date or a Time" do
      expect(ends_at_for("2999-01-01 10:30")).to eq(Time.utc(2999, 1, 1, 10, 30))
      expect(ends_at_for("2999-01-01T10:30:00+02:00")).to eq(Time.utc(2999, 1, 1, 8, 30))
      expect(ends_at_for(Date.new(2999, 1, 1))).to eq(Time.utc(2999, 1, 1))
      expect(ends_at_for(Time.utc(2999, 2, 3))).to eq(Time.utc(2999, 2, 3))
    end

    it "keeps the instant of a DateTime, whatever offset it names" do
      ends = ends_at_for(DateTime.new(2999, 1, 1, 10, 30, 0, "+02:00"))

      expect(ends).to be_a(Time)
      expect(ends).to eq(Time.utc(2999, 1, 1, 8, 30))
    end

    it "refuses a window bound that is not a Time, a Date, or a date String, naming the bound" do
      expect { ends_at_for(20_990_101) }.to raise_error(
        Squishling::ConfigurationError,
        "Triage squish_experiment :haiku window ends_at: must be a Time, a Date, or a date String, got Integer"
      )
      expect do
        triage_class do
          hypothesis "x", lowers: :cost
          window starts_at: :tomorrow, ends_at: "2999-01-01"
          challenger traffic_percent: 5, model: "haiku"
        end
      end.to raise_error(Squishling::ConfigurationError,
        "Triage squish_experiment :haiku window starts_at: must be a Time, a Date, or a date String, got Symbol")
    end

    context "when Time.zone is set (Rails)" do
      # Time.zone with the given parse and local, for the block.
      def with_time_zone(parse: ->(_text) {}, local: ->(*_fields) {})
        zone = Object.new
        zone.define_singleton_method(:parse) { |text| parse.call(text) }
        zone.define_singleton_method(:local) { |*fields| local.call(*fields) }
        Time.define_singleton_method(:zone) { zone }
        yield
      ensure
        Time.singleton_class.remove_method(:zone)
      end

      it "reads a date String in Time.zone" do
        ends = with_time_zone(parse: ->(_text) { Time.utc(2999, 5, 5) }) { ends_at_for("2999-05-05") }

        expect(ends).to eq(Time.utc(2999, 5, 5))
      end

      it "starts a Date at midnight in Time.zone" do
        local = ->(*fields) { Time.new(*fields, 0, 0, 0, "-05:00") }

        ends = with_time_zone(local:) { ends_at_for(Date.new(2999, 1, 1)) }

        expect(ends).to eq(Time.utc(2999, 1, 1, 5))
      end

      it "refuses a String Time.zone can't read" do
        expect { with_time_zone { ends_at_for("soon") } }
          .to raise_error(Squishling::ConfigurationError, /window ends_at: must be a date or time, got "soon"/)
      end
    end

    it "describes a challenger setting that isn't plain data by its class, never by its contents" do
      with_range = lambda do |range|
        triage_class do
          hypothesis "x", lowers: :cost
          window ends_at: "2999-01-01"
          challenger traffic_percent: 5, params: { stop: range }
        end.squishling_experiment(:call)
      end

      experiment = with_range.call(1..3)

      expect(experiment.challenger_summary).to eq(changed: ["params"], settings: { "params" => { "stop" => "Range" } })
      expect(experiment.fingerprint).to eq(with_range.call(4..9).fingerprint)
      expect(experiment.fingerprint).not_to eq(triage_class(&haiku_only).squishling_experiment(:call).fingerprint)
    end

    {
      "no hypothesis" => [proc {
        window ends_at: "2999-01-01"
        challenger traffic_percent: 5, model: "haiku"
      }, /needs a hypothesis/],
      "no window" => [proc {
        hypothesis "x", lowers: :cost
        challenger traffic_percent: 5, model: "haiku"
      }, /needs a window with ends_at:/],
      "no challenger" => [proc {
        hypothesis "x", lowers: :cost
        window ends_at: "2999-01-01"
      }, /needs a challenger/],
      "two challengers" => [proc {
        challenger traffic_percent: 5, model: "haiku"
        challenger traffic_percent: 5, model: "opus"
      }, /declares challenger twice; an experiment has one challenger/],
      "a hypothesis without signals" => [proc { hypothesis "x" }, /needs lowers:, raises:, or holds:/],
      "a hypothesis without text" => [proc { hypothesis lowers: :cost }, /needs its text/],
      "a signal in two lists" => [proc { hypothesis "x", lowers: :cost, holds: :cost }, /names :cost in more than one/],
      "a signal that isn't a name" => [proc { hypothesis "x", lowers: 3 }, /signals must be Symbols/],
      "an end before the start" => [proc {
        window starts_at: "2999-02-01", ends_at: "2999-01-01"
      }, /ends_at: must be after starts_at:/],
      "a date that isn't one" => [proc { window ends_at: "soon" }, /ends_at: must be a date or time/],
      "no end" => [proc { window starts_at: "2999-01-01" }, /window needs ends_at:/],
      "a squawk_on_end that isn't a boolean" => [proc {
        window ends_at: "2999-01-01", squawk_on_end: 1
      }, /true or false/],
      "a bad split" => [proc { split_by 3 }, /split_by must name an input or be a Proc/],
      "no traffic_percent" => [proc { challenger model: "haiku" }, /traffic_percent: above 0 and below 100/],
      "a traffic_percent of 100" => [proc { challenger traffic_percent: 100, model: "haiku" }, /below 100/],
      "a traffic_percent below a bucket" => [proc { challenger traffic_percent: 0.001, model: "haiku" }, /above 0/],
      "a change to the contract" => [proc { challenger traffic_percent: 5, output_schema: {} }, /method's contract/],
      "an unknown key" => [proc { challenger traffic_percent: 5, colour: "red" }, /doesn't take :colour/],
      "an adapter without a model" => [proc {
        challenger traffic_percent: 5, adapter: :local
      }, /adapter: needs model:/],
      "an adapter with an escalation" => [proc {
        challenger traffic_percent: 5, model: "a", escalation: ["b"], adapter: :local
      }, /adapter: goes on each escalation: step/],
      "a squish: that isn't a rule" => [proc { challenger traffic_percent: 5, squish: :yes }, /squish: must be true/],
      "an implementation that isn't a name" => [proc { challenger traffic_percent: 5, implementation: 3 },
                                                /implementation: must name an instance method/],
      "revert_on a Squishling error" => [proc {
        challenger traffic_percent: 5, model: "haiku", revert_on: [Squishling::InvalidOutputError]
      }, /can't name Squishling's own errors/],
      "revert_on a non-StandardError" => [proc {
        challenger traffic_percent: 5, model: "haiku", revert_on: [NotImplementedError]
      }, /inherit StandardError/],
      "a challenger that changes nothing" => [proc { challenger traffic_percent: 5 }, /changes nothing/],
      "a challenger that only names reverts" => [proc { challenger traffic_percent: 5, revert_on: [IOError] },
                                                 /changes nothing/],
      "a provider without a model" => [proc {
        hypothesis "x", lowers: :cost
        window ends_at: "2999-01-01"
        challenger traffic_percent: 5, provider: :openai
      }, /challenger provider: needs a model:/],
      "an override that changes a field's type" => [proc {
        hypothesis "x", lowers: :cost
        window ends_at: "2999-01-01"
        challenger(traffic_percent: 5) { output_schema_override { integer :priority } }
      }, /priority must keep its type in the output schema/],
      "an override of a field the schema lacks" => [proc {
        hypothesis "x", lowers: :cost
        window ends_at: "2999-01-01"
        challenger(traffic_percent: 5) { output_schema_override { string :team } }
      }, /the output schema has no field team/],
      "an override with no fields" => [proc {
        challenger(traffic_percent: 5) { output_schema_override { nil } }
      }, /declares no fields/],
      "a challenger block without an override" => [proc {
        challenger(traffic_percent: 5) { nil }
      }, /block needs an output_schema_override/],
      "two output_schema_overrides" => [proc {
        challenger(traffic_percent: 5) do
          output_schema_override { string :priority, description: "a" }
          output_schema_override { string :priority, description: "b" }
        end
      }, /output_schema_override twice/],
      "an output_schema_override without a block" => [proc {
        challenger(traffic_percent: 5) { output_schema_override }
      }, /needs a block/],
      "arguments: that isn't a Hash" => [proc {
        challenger traffic_percent: 5, arguments: [:text]
      }, /challenger arguments: needs a Hash of argument name => Proc, got Array/],
      "arguments: with a key that isn't a name" => [proc {
        challenger traffic_percent: 5, arguments: { 1 => ->(value, **) { value } }
      }, /challenger arguments: needs a Hash of argument name => Proc, got 1 as a key/],
      "arguments: with a value that isn't a Proc" => [proc {
        challenger traffic_percent: 5, arguments: { text: "upcase" }
      }, /challenger arguments: :text needs a Proc, got String/]
    }.each do |what, (body, message)|
      it "refuses #{what}" do
        expect { triage_class(&body) }.to raise_error(Squishling::ConfigurationError, message)
      end
    end

    describe "challenger arguments:" do
      it "coerces a String argument name to a Symbol" do
        klass = triage_class do
          hypothesis "x", lowers: :cost
          window ends_at: "2999-01-01"
          challenger traffic_percent: 50, arguments: { "text" => ->(value, **) { value.upcase } }
        end

        expect(klass.squishling_experiment(:call).challenger.arguments.keys).to eq([:text])
      end

      it "describes and fingerprints the transform Proc by where it is defined, not its behavior" do
        make = lambda do |transform|
          triage_class do
            hypothesis "x", lowers: :cost
            window ends_at: "2999-01-01"
            challenger traffic_percent: 50, arguments: { text: transform }
          end.squishling_experiment(:call)
        end
        transform_a = ->(value, **) { value }
        transform_b = ->(value, **) { value }

        experiment_a = make.call(transform_a)

        expect(experiment_a.challenger_summary).to eq(
          changed: ["arguments"],
          settings: { "arguments" => { "text" => { "rule" => transform_a.source_location.join(":") } } }
        )
        expect(experiment_a.fingerprint).to eq(make.call(transform_a).fingerprint)
        expect(experiment_a.fingerprint).not_to eq(make.call(transform_b).fingerprint)
      end

      it "raises at class load when the method's inputs are already known" do
        expect do
          Class.new do
            include Squishling

            squishling model: "sonnet"
            purpose "Triage."
            output_schema { string :priority }

            def self.to_s = "Triage"

            def call(text:) = { priority: text }

            squish_experiment :haiku do
              hypothesis "x", lowers: :cost
              window ends_at: "2999-01-01"
              challenger traffic_percent: 50, arguments: { bogus: ->(value, **) { value } }
            end
          end
        end.to raise_error(Squishling::ConfigurationError,
          "Triage#call challenger arguments: names :bogus, which is not an input of the method (inputs: text)")
      end

      it "defers the check to Squishling.verify when the method isn't declared with inputs yet" do
        klass = triage_class do
          hypothesis "x", lowers: :cost
          window ends_at: "2999-01-01"
          challenger traffic_percent: 50, arguments: { bogus: ->(value, **) { value } }
        end
        klass.define_method(:call) { |text:| { priority: text } }

        expect(Squishling.verify(klass).problems.map(&:message)).to include(
          "challenger arguments: names :bogus, which is not an input of the method (inputs: text)"
        )
      end

      it "raises at class load for a transform that forgot ** and would crash a real call" do
        expect do
          Class.new do
            include Squishling

            squishling model: "sonnet"
            purpose "Triage."
            output_schema { string :priority }

            def self.to_s = "Triage"

            def call(text:) = { priority: text }

            squish_experiment :haiku do
              hypothesis "x", lowers: :cost
              window ends_at: "2999-01-01"
              challenger traffic_percent: 50, arguments: { text: ->(value) { "#{value.upcase}!" } }
            end
          end
        end.to raise_error(Squishling::ConfigurationError,
          "Triage#call challenger arguments: :text doesn't accept the method's inputs as keywords (add **)")
      end

      it "raises at class load for a bad transform shape even on a pure LLM method, whose inputs aren't known yet" do
        # Unlike the unknown-argument-name check, the shape check doesn't need to know the method's input names: a
        # transform's own callable shape is wrong (or not) independent of them, so it isn't deferred by open: (see
        # Experiment.argument_problems).
        expect do
          triage_class do
            hypothesis "x", lowers: :cost
            window ends_at: "2999-01-01"
            challenger traffic_percent: 50, arguments: { text: ->(value) { "#{value.upcase}!" } }
          end
        end.to raise_error(Squishling::ConfigurationError,
          "Triage#call challenger arguments: :text doesn't accept the method's inputs as keywords (add **)")
      end
    end

    it "checks an override against the method it tests, leaving an experiment without a method to verify" do
      single = Class.new do
        include Squishling

        squishling model: "sonnet"
        purpose "Triage."
        squish(:triage) { string :priority }
      end
      expect do
        single.squish_experiment(:x) do
          hypothesis "x", lowers: :cost
          window ends_at: "2999-01-01"
          challenger(traffic_percent: 5) { output_schema_override { string :priority, description: "y" } }
        end
      end.not_to raise_error

      two = Class.new do
        include Squishling

        squishling model: "sonnet"
        purpose "Triage."
        output_schema { string :a } # so call is in use too: the experiment can't tell which method it tests
        squish(:triage) { string :priority }

        def self.to_s = "Two"
      end
      expect do
        two.squish_experiment(:y) do
          hypothesis "x", lowers: :cost
          window ends_at: "2999-01-01"
          challenger(traffic_percent: 5) { output_schema_override { string :priority, description: "y" } }
        end
      end.not_to raise_error
      expect(Squishling.verify(two).problems.map(&:message)).to include(a_string_starting_with("needs on:"))
    end

    it "refuses a name that isn't one, an on: that isn't a method name, and a missing block" do
      klass = triage_class(&haiku_only)

      expect { klass.squish_experiment("bad name") { nil } }.to raise_error(Squishling::ConfigurationError, /name/)
      expect { klass.squish_experiment(:other, on: 3) { nil } }.to raise_error(Squishling::ConfigurationError, /on:/)
      expect { klass.squish_experiment(:other) }.to raise_error(Squishling::ConfigurationError, /needs a block/)
    end

    it "takes any method, an operator one included: what an outer-loop agent can send is the agent's concern" do
      klass = stub_const("Ns::Calc", Class.new do
        include Squishling

        squishling model: "sonnet"
        purpose "Add."
        output_schema { number :total }
        squish(:+) { number :total }
      end)

      expect do
        klass.squish_experiment(:haiku, on: :+) do
          hypothesis "x", lowers: :cost
          window ends_at: "2999-01-01"
          challenger traffic_percent: 5, model: "haiku"
        end
      end.not_to raise_error
      expect(Squishling.verify(klass).problems.map(&:message).grep(/Coolhand/)).to be_empty
    end

    it "refuses a second experiment on the same method" do
      klass = triage_class(&haiku_only)

      expect { klass.squish_experiment(:again, &haiku_only) }
        .to raise_error(Squishling::ConfigurationError, /already has an experiment/)
    end
  end

  describe "assignment" do
    let(:assignment) { Squishling::Experiment::Assignment }

    it "hashes a unit to the same bucket in every process (pinned, so a change to the hash can't slip in)" do
      expect(assignment.bucket("Triage#call/haiku", "acct-1")).to eq(9622)
      expect(assignment.bucket("Triage#call/other", "acct-1")).not_to eq(9622)
    end

    it "only moves units from the champion to the challenger when the share grows" do
      buckets = (1..2_000).map { |n| assignment.bucket("Triage#call/haiku", "acct-#{n}") }
      at10 = buckets.map { |bucket| assignment.arm(bucket, 10) }
      at20 = buckets.map { |bucket| assignment.arm(bucket, 20) }

      expect(at10.zip(at20)).not_to include(%i[challenger champion])
      expect(at10.count(:challenger)).to be_within(80).of(200)
      expect(at20.count(:challenger)).to be_within(100).of(400)
    end

    it "gives every call of one unit the same arm, and tags the calls" do
      klass = triage_class do
        hypothesis "Haiku is enough", lowers: :cost
        window ends_at: "2999-01-01"
        split_by :account_id
        challenger traffic_percent: 50, model: "haiku"
      end
      answer_by_model("sonnet" => { "priority" => "high" }, "haiku" => { "priority" => "low" })

      by_account = (1..20).to_h do |n|
        answers = Array.new(3) { klass.call(text: "x", account_id: "acct-#{n}").priority }
        [n, answers.uniq]
      end

      expect(by_account.values).to all(satisfy { |answers| answers.size == 1 })
      expect(by_account.values.flatten.uniq).to contain_exactly("high", "low")
      buckets = agent.exposures.group_by(&:unit_bucket).transform_values { |list| list.map(&:arm).uniq }
      expect(buckets.values).to all(satisfy { |arms| arms.size == 1 })
      expect(agent.exposures.map(&:unit).uniq).to eq([{ kind: "input", name: "account_id" }])
    end

    it "assigns by the call id, as the caller supplied it, when there is no split_by (so the caller picks the arm)" do
      klass = triage_class do
        hypothesis "Haiku is enough", lowers: :cost
        window ends_at: "2999-01-01"
        challenger traffic_percent: 50, model: "haiku"
      end
      answer_by_model("sonnet" => { "priority" => "high" }, "haiku" => { "priority" => "low" })
      key = "Triage#call/haiku"
      ids = (1..200).map { |n| "id-#{n}" }
      arm_of = ->(id) { assignment.arm(assignment.bucket(key, id), 50) }
      on_challenger = ids.find { |id| arm_of.call(id) == :challenger }
      on_champion = ids.find { |id| arm_of.call(id) == :champion }

      2.times do
        expect(Squishling.with_call_id(on_challenger) { klass.call(text: "x") }.priority).to eq("low")
        expect(Squishling.with_call_id(on_champion) { klass.call(text: "x") }.priority).to eq("high")
      end

      expect(agent.exposures.map(&:unit_bucket).uniq)
        .to contain_exactly(assignment.bucket(key, on_challenger), assignment.bucket(key, on_champion))
    end

    it "groups by a Proc's unit, and says where the Proc is" do
      klass = triage_class do
        hypothesis "x", lowers: :cost
        window ends_at: "2999-01-01"
        split_by ->(text:, **) { text.split.first }
        challenger traffic_percent: 50, model: "haiku"
      end
      answer_by_model("sonnet" => { "priority" => "high" }, "haiku" => { "priority" => "low" })

      klass.call(text: "acme one")
      klass.call(text: "acme two")

      first, second = agent.exposures
      expect(first.unit_bucket).to eq(second.unit_bucket)
      expect(first.unit).to include(kind: "rule", name: a_string_including("experiment_spec.rb:"))
    end

    it "sends a call whose unit is nil to the champion, unreported, and warns once" do
      klass = triage_class do
        hypothesis "x", lowers: :cost
        window ends_at: "2999-01-01"
        split_by :account_id
        challenger traffic_percent: 99.99, model: "haiku"
      end
      answer_by_model("sonnet" => { "priority" => "high" })

      2.times { expect(klass.call(text: "x", account_id: nil).priority).to eq("high") }

      expect(agent.exposures).to be_empty
      expect(agent.calls.map(&:experiment)).to eq([nil, nil])
      expect(log.string.scan("split_by gave nil").size).to eq(1)
    end

    it "resolves a declared call id once for a call whose unit is nil" do
      ids = []
      klass = triage_class do
        hypothesis "x", lowers: :cost
        window ends_at: "2999-01-01"
        split_by ->(**) {}
        challenger traffic_percent: 50, model: "haiku"
      end
      klass.squishling(call_id: lambda { |text:, **|
        ids << text
        text
      })
      answer_by_model("sonnet" => { "priority" => "high" })

      klass.call(text: "t1")

      expect(ids).to eq(["t1"])
      expect(log.string).not_to include("gave an id a second time")
    end

    describe "a unit that can't be hashed" do
      # The rule reads the unit from this, so it can be an object the call's own arguments couldn't carry.
      let(:holder) { {} }
      let(:by_input) do
        triage_class do
          hypothesis "x", lowers: :cost
          window ends_at: "2999-01-01"
          split_by :account
          challenger traffic_percent: 99.99, model: "haiku"
        end
      end
      let(:by_rule) do
        unit = holder
        triage_class do
          hypothesis "x", lowers: :cost
          window ends_at: "2999-01-01"
          split_by ->(**) { unit[:value] }
          challenger traffic_percent: 99.99, model: "haiku"
        end
      end
      let(:secret) { Struct.new(:secret).new("hunter2") }
      # Strings that aren't text can't be an argument (the payload refuses them), but a rule can derive one.
      let(:bad_strings) do
        [(+"\xFF\xFE").force_encoding(Encoding::UTF_8), (+"caf\xE9").force_encoding(Encoding::BINARY),
         (+"\x00\xD8").force_encoding(Encoding::UTF_16LE)]
      end

      def call_with(how, unit)
        return by_input.call(text: "x", account: unit) if how == :by_input

        holder[:value] = unit
        by_rule.call(text: "x")
      end

      %i[by_input by_rule].each do |how|
        it "sends the call to the champion, unreported, and names only the class once (#{how})" do
          answer_by_model("sonnet" => { "priority" => "high" })
          units = [1.5, %w[a b], { a: 1 }]
          units += [Object.new, secret, *bad_strings] if how == :by_rule

          units.each { |unit| expect(call_with(how, unit).priority).to eq("high") }

          expect(agent.exposures).to be_empty
          expect(agent.calls.map(&:experiment).uniq).to eq([nil])
          expect(log.string.scan("split_by gave a").size).to eq(1)
          expect(log.string).to include("Triage#call/haiku: split_by gave a Float, which can't be a unit")
          expect(log.string).not_to include("hunter2")
        end
      end

      it "never writes the value of a bad unit to the log" do
        answer_by_model("sonnet" => { "priority" => "high" })

        2.times { call_with(:by_rule, secret) }

        expect(log.string).to include("split_by gave a #{secret.class}")
        expect(log.string).not_to include("hunter2")
      end

      it "says a String that isn't valid text is that, without its bytes" do
        answer_by_model("sonnet" => { "priority" => "high" })

        call_with(:by_rule, bad_strings.first)

        expect(log.string).to include("split_by gave a String that isn't valid text, so those calls get the champion")
      end

      it "warns about each kind of bad unit separately, each once" do
        answer_by_model("sonnet" => { "priority" => "high" })

        2.times do
          call_with(:by_input, nil)
          call_with(:by_input, 1.5)
        end

        expect(log.string.scan("split_by gave nil").size).to eq(1)
        expect(log.string.scan("split_by gave a Float").size).to eq(1)
      end

      it "hashes a String of another encoding as the same text in UTF-8" do
        answer_by_model("sonnet" => { "priority" => "high" }, "haiku" => { "priority" => "low" })
        text = "café"
        same = [text, text.encode(Encoding::UTF_16LE), text.encode(Encoding::ISO_8859_1), text.to_sym, text.b]

        same.each { |account| call_with(:by_input, account) }

        expect(agent.exposures.size).to eq(5)
        expect(agent.exposures.map(&:unit_bucket).uniq.size).to eq(1)
        expect(log.string).not_to include("split_by gave")
      end

      it "doesn't warn on a forced arm, which doesn't need a unit" do
        answer_by_model("haiku" => { "priority" => "low" })

        Squishling::Experiment.forcing(by_input, :haiku, :challenger) do
          expect(by_input.call(text: "x", account: 1.5).priority).to eq("low")
        end

        expect(log.string).not_to include("split_by gave")
      end

      it "still takes a Symbol and an Integer" do
        answer_by_model("sonnet" => { "priority" => "high" }, "haiku" => { "priority" => "low" })

        call_with(:by_input, :acct)
        call_with(:by_input, 42)

        expect(agent.exposures.size).to eq(2)
      end

      it "lets an error the split_by Proc raises propagate, as your own code's" do
        klass = triage_class do
          hypothesis "x", lowers: :cost
          window ends_at: "2999-01-01"
          split_by ->(**) { raise KeyError, "no account" }
          challenger traffic_percent: 50, model: "haiku"
        end

        expect { klass.call(text: "x") }.to raise_error(KeyError, "no account")
      end
    end

    it "assigns nothing before the window opens, or with experiments turned off" do
      klass = triage_class do
        hypothesis "x", lowers: :cost
        window starts_at: "2998-01-01", ends_at: "2999-01-01"
        challenger traffic_percent: 99.99, model: "haiku"
      end
      answer_by_model("sonnet" => { "priority" => "high" })

      expect(klass.call(text: "x").priority).to eq("high")
      expect(agent.exposures).to be_empty
      expect(agent.calls.map(&:arm)).to eq([nil])
    end

    it "sends everyone to the champion when experiments are turned off" do
      klass = triage_class do
        hypothesis "x", lowers: :cost
        window ends_at: "2999-01-01"
        challenger traffic_percent: 99.99, model: "haiku"
      end
      Squishling.config.experiments_enabled = false
      answer_by_model("sonnet" => { "priority" => "high" })

      expect(klass.call(text: "x").priority).to eq("high")
      expect(agent.exposures).to be_empty
    end

    it "puts every call on a forced arm, whatever the window or the share" do
      klass = triage_class do
        hypothesis "x", lowers: :cost
        window starts_at: "2998-01-01", ends_at: "2999-01-01"
        challenger traffic_percent: 0.01, model: "haiku"
      end
      Squishling.config.experiments_enabled = false
      answer_by_model("sonnet" => { "priority" => "high" }, "haiku" => { "priority" => "low" })

      answer = Squishling::Experiment.forcing(klass, :haiku, :challenger) { klass.call(text: "x").priority }

      expect(answer).to eq("low")
      expect(sole(agent.exposures).arm).to eq(:challenger)
    end
  end

  describe "when the outer-loop agent says the experiment no longer runs" do
    it "sends every call to the champion, untagged and unreported, and says so once" do
      asked = []
      agent.define_singleton_method(:experiment_running?) do |key, fingerprint|
        asked << [key, fingerprint]
        false
      end
      klass = triage_class(&haiku_only)
      answer_by_model("sonnet" => { "priority" => "high" })

      2.times { expect(klass.call(text: "x").priority).to eq("high") }

      expect(agent.exposures).to be_empty
      expect(agent.calls.map(&:arm)).to eq([nil, nil])
      expect(asked.first).to eq(["Triage#call/haiku", klass.squishling_experiment(:call).fingerprint])
      expect(log.string.scan("no longer running").size).to eq(1)
    end

    it "keeps the experiment running when the agent answers true or nil, or has no such hook" do
      klass = triage_class(&haiku_only)
      answer_by_model("sonnet" => { "priority" => "high" }, "haiku" => { "priority" => "low" })
      [true, nil].each do |answer|
        agent.define_singleton_method(:experiment_running?) { |*| answer }
        klass.call(text: "x")
      end

      expect(agent.calls.map(&:arm)).to all(be_a(Symbol))
    end
  end

  describe "when the window has closed" do
    let(:ended) do
      triage_class do
        hypothesis "x", lowers: :cost
        window ends_at: "2000-01-01", squawk_on_end: true
        challenger traffic_percent: 99.99, model: "haiku"
      end
    end

    it "sends everyone to the champion, and tells it once per process: log, agent, and squawk" do
      reports = []
      Squishling.config.squawk = ->(**report) { reports << report }
      answer_by_model("sonnet" => { "priority" => "high" })

      2.times { expect(ended.call(text: "x").priority).to eq("high") }

      expect(agent.exposures).to be_empty
      ending = sole(agent.endings)
      expect(ending.to_h).to include(experiment: "Triage#call/haiku", name: :haiku, label: "Triage#call",
        ends_at: Time.utc(2000, 1, 1))
      expect(ending.fingerprint).to eq(ended.squishling_experiment(:call).fingerprint)
      expect(log.string.scan("the experiment ended").size).to eq(1)
      notice = reports.find { |report| report[:metadata][:experiment_ended] }
      expect(notice).to include(output: nil, error: nil)
      expect(notice[:metadata]).to include(experiment: "Triage#call/haiku", final: true,
        experiment_ended: Time.utc(2000, 1, 1))
      expect(reports.count { |report| report[:metadata][:experiment_ended] }).to eq(1)
    end

    it "sends no squawk report without squawk_on_end:" do
      klass = triage_class do
        hypothesis "x", lowers: :cost
        window ends_at: "2000-01-01"
        challenger traffic_percent: 5, model: "haiku"
      end
      reports = []
      Squishling.config.squawk = ->(**report) { reports << report }
      answer_by_model("sonnet" => { "priority" => "high" })

      klass.call(text: "x")

      expect(reports.map { |report| report[:metadata][:experiment_ended] }).to eq([nil])
      expect(agent.endings.size).to eq(1)
    end
  end

  describe "when the window has closed and the notice's own hooks raise" do
    let(:ended) do
      triage_class do
        hypothesis "x", lowers: :cost
        window ends_at: "2000-01-01", squawk_on_end: true
        challenger traffic_percent: 99.99, model: "haiku"
      end
    end

    it "logs the class of a raising experiment_ended, serves the champion, and doesn't tell again" do
      told = 0
      agent.define_singleton_method(:experiment_ended) do |_ending|
        told += 1
        raise KeyError, "secret message"
      end
      answer_by_model("sonnet" => { "priority" => "high" })

      3.times { expect(ended.call(text: "x").priority).to eq("high") }

      expect(told).to eq(1)
      expect(agent.exposures).to be_empty
      expect(log.string.scan("the end-of-experiment notice raised (KeyError)").size).to eq(1)
      expect(log.string).not_to include("secret message")
    end

    it "logs the class of a squawk hook that raises on the end report's nil output, and still serves the call" do
      Squishling.config.squawk = ->(output:, metadata:, **) { output.fetch(:x) if metadata[:experiment_ended] }
      answer_by_model("sonnet" => { "priority" => "high" })

      2.times { expect(ended.call(text: "x").priority).to eq("high") }

      expect(log.string.scan("the end-of-experiment notice raised (NoMethodError)").size).to eq(1)
      expect(log.string).not_to include("undefined method")
      expect(sole(agent.endings).experiment).to eq("Triage#call/haiku")
    end

    it "still sends the squawk report when experiment_ended raises" do
      agent.define_singleton_method(:experiment_ended) { |_ending| raise "boom" }
      reports = []
      Squishling.config.squawk = ->(**report) { reports << report }
      answer_by_model("sonnet" => { "priority" => "high" })

      ended.call(text: "x")

      expect(reports.count { |report| report[:metadata][:experiment_ended] }).to eq(1)
    end

    it "still sends the end report to the agent's report when the squawk hook before it raises" do
      Squishling.config.squawk = ->(metadata:, **) { raise "hook broke" if metadata[:experiment_ended] }
      reported = []
      agent.define_singleton_method(:report) { |output:, metadata:, error:| reported << [output, metadata, error] }
      answer_by_model("sonnet" => { "priority" => "high" })

      expect(ended.call(text: "x").priority).to eq("high")

      expect(log.string.scan("the end-of-experiment notice raised (RuntimeError)").size).to eq(1)
      expect(reported.count { |(_, metadata, _)| metadata[:experiment_ended] }).to eq(1)
    end

    it "doesn't swallow an agent's own exception from experiment_running?" do
      agent.define_singleton_method(:experiment_running?) { |*| raise ArgumentError, "agent broke" }
      klass = triage_class(&haiku_only)

      expect { klass.call(text: "x") }.to raise_error(ArgumentError, "agent broke")
    end
  end

  describe "a call on the challenger" do
    def forced(klass, arm = :challenger, &)
      Squishling::Experiment.forcing(klass, :haiku, arm, &)
    end

    it "makes its requests with the challenger's settings, tagged, and reports the exposure" do
      klass = triage_class(&haiku_only)
      answer_by_model("haiku" => FakeChat::Response.new({ "priority" => "low" }, "haiku",
        { input_tokens: 10, output_tokens: 3, cache_read_tokens: 2 }))
      squawked = []
      Squishling.config.squawk = ->(metadata:, **) { squawked << metadata }

      result = Squishling.with_call_id("ticket-9") do |handle|
        forced(klass) { klass.call(text: "x") }.tap do
          expect(handle.experiment).to eq("Triage#call/haiku")
          expect(handle.arm).to eq(:challenger)
          expect(handle.inspect).to include('experiment="Triage#call/haiku" arm=:challenger')
        end
      end

      expect(result.priority).to eq("low")
      fingerprint = klass.squishling_experiment(:call).fingerprint
      call = sole(agent.calls)
      expect(call.to_h).to include(experiment: "Triage#call/haiku", arm: :challenger, fingerprint:, model: "haiku",
        call_id: "ticket-9", request_id: "ticket-9.1")
      expect(sole(squawked)).to include(experiment: "Triage#call/haiku", arm: :challenger, fingerprint:,
        rescued: false)
      exposure = sole(agent.exposures)
      expect(exposure.to_h).to include(experiment: "Triage#call/haiku", name: :haiku, label: "Triage#call",
        arm: :challenger, fingerprint:, traffic_percent: 50.0, unit: { kind: "call" }, call_id: "ticket-9",
        request_ids: ["ticket-9.1"], accepted_request_id: "ticket-9.1", loss_request_id: nil)
      expect(exposure.unit_bucket).to eq(Squishling::Experiment::Assignment.bucket("Triage#call/haiku", "ticket-9"))
      expect(exposure.facts.to_h).to include(squished: true, attempts: 1, fallback: false, reverted: false,
        error: nil, error_message: nil, tokens: { input: 10, output: 3, cache_read: 2, cache_write: 0 })
      expect(exposure.facts.latency_ms).to be_a(Integer)
      expect(exposure.occurred_at).to be_utc
    end

    it "counts only positive token counts, so a provider's negative one can't skew the exposure" do
      klass = triage_class(&haiku_only)
      answer_by_model("haiku" => FakeChat::Response.new({ "priority" => "low" }, "haiku",
        { input_tokens: -50, output_tokens: 3, cache_read_tokens: 2 }))

      forced(klass) { klass.call(text: "x") }

      expect(sole(agent.exposures).facts.tokens).to eq(input: 0, output: 3, cache_read: 2, cache_write: 0)
    end

    it "sends the challenger's field descriptions, and returns a result of the method's own type" do
      klass = triage_class do
        hypothesis "x", lowers: :corrections
        window ends_at: "2999-01-01"
        challenger traffic_percent: 50 do
          output_schema_override { string :priority, description: "One of low, medium, high." }
        end
      end
      chats = stub_llm({ "priority" => "low" }, { "priority" => "high" })

      challenger = forced(klass) { klass.call(text: "x") }
      champion = forced(klass, :champion) { klass.call(text: "x") }

      sent = chats.map { |chat| chat.schema.dig("schema", "properties", "priority", "description") }
      expect(sent).to eq(["One of low, medium, high.", "How urgent."])
      expect(challenger.class).to equal(champion.class)
      expect(agent.exposures.map(&:arm)).to eq(%i[challenger champion])
    end

    it "sends the challenger's transformed argument, and the champion's original value" do
      klass = triage_class do
        hypothesis "Markdown-preserving extraction reads as well", lowers: :cost
        window ends_at: "2999-01-01"
        challenger traffic_percent: 50, arguments: { text: ->(value, **) { value.upcase } }
      end
      chats = stub_llm({ "priority" => "low" }, { "priority" => "high" })

      challenger = forced(klass) { klass.call(text: "x") }
      champion = forced(klass, :champion) { klass.call(text: "x") }

      sent = chats.map { |chat| JSON.parse(chat.messages.first).dig("arguments", "text") }
      expect(sent).to eq(["X", "x"])
      expect(challenger.priority).to eq("low")
      expect(champion.priority).to eq("high")
    end

    it "doesn't send an argument the caller didn't pass, even when the challenger declares a transform for it" do
      klass = triage_class do
        hypothesis "x", lowers: :cost
        window ends_at: "2999-01-01"
        challenger traffic_percent: 50, arguments: { hint: ->(value, **) { value.upcase } }
      end
      chats = stub_llm({ "priority" => "low" })

      forced(klass) { klass.call(text: "x") }

      expect(JSON.parse(chats.first.messages.first)["arguments"]).to eq("text" => "x")
      expect(agent.exposures).to be_empty
    end

    it "instance_execs the transform against the receiver, given the full inputs hash" do
      klass = triage_class do
        hypothesis "x", lowers: :cost
        window ends_at: "2999-01-01"
        challenger traffic_percent: 50,
          arguments: { text: ->(value, **inputs) { "#{prefix}-#{value}-#{inputs[:suffix]}" } }
      end
      klass.define_method(:prefix) { "pre" }
      klass.send(:private, :prefix)
      chats = stub_llm({ "priority" => "low" })

      forced(klass) { klass.call(text: "x", suffix: "end") }

      expect(JSON.parse(chats.first.messages.first).dig("arguments", "text")).to eq("pre-x-end")
    end

    it "keeps the champion's retry on the original value after the challenger reverts" do
      klass = triage_class do
        hypothesis "x", lowers: :cost
        window ends_at: "2999-01-01"
        challenger traffic_percent: 50, arguments: { text: ->(value, **) { value.upcase } }
      end
      chats = stub_llm({ "priority" => 1 }, { "priority" => "high" }) # the first reply is invalid output

      result = forced(klass) { klass.call(text: "x") }

      expect(result.priority).to eq("high")
      sent = chats.map { |chat| JSON.parse(chat.messages.first).dig("arguments", "text") }
      expect(sent).to eq(["X", "x"])
      expect(sole(agent.exposures).facts.reverted).to be(true)
    end

    it "holds the challenger's output to its own rules, with the champion's result type" do
      klass = triage_class do
        hypothesis "A third level helps", raises: :feedback
        window ends_at: "2999-01-01"
        challenger traffic_percent: 50 do
          output_schema_override { string :priority, enum: %w[low medium high] }
        end
      end
      klass.output_schema { string :priority, enum: %w[low high] }
      answer_by_model("sonnet" => { "priority" => "medium" })

      challenger = forced(klass) { klass.call(text: "x") }

      expect(challenger.priority).to eq("medium")
      expect(challenger).to be_a(klass.squishling_definition(:call).schema.result_class)
      expect { forced(klass, :champion) { klass.call(text: "x") } }.to raise_error(Squishling::InvalidOutputError)
    end

    describe "with a definition its override shares between fields" do
      # A method whose fields share a definition, and a challenger that redeclares it with these levels.
      def levels_class(levels)
        Class.new do
          include Squishling

          squishling model: "sonnet"
          purpose "Rate the ticket."
          output_schema do
            define(:level) { string enum: %w[low high] }
            array :levels, of: :level
            array :history, of: :level
          end

          def self.to_s = "Rating"

          squish_experiment(:levels) do
            hypothesis "A third level helps", raises: :feedback
            window ends_at: "2999-01-01"
            challenger traffic_percent: 50 do
              output_schema_override do
                define(:level) { string enum: levels }
                array :levels, of: :level
              end
            end
          end
        end
      end

      it "sends the challenger's definition and accepts what it allows, in one request" do
        klass = levels_class(%w[low high urgent])
        chats = stub_llm({ "levels" => ["urgent"], "history" => ["low"] })

        result = Squishling::Experiment.forcing(klass, :levels, :challenger) { klass.call(text: "x") }

        expect(result.levels).to eq(["urgent"])
        expect(sole(chats).schema["schema"]["$defs"].values.map { |level| level["enum"] })
          .to eq([%w[low high], %w[low high urgent]])
        expect(Squishling.verify(klass)).to be_ok
      end

      it "gives challengers that differ only in the definition different fingerprints" do
        prints = [%w[low high urgent], %w[low high critical]].map do |levels|
          levels_class(levels).squishling_experiments.values.first.fingerprint
        end

        expect(prints.uniq.size).to eq(2)
      end

      it "leaves the fingerprint of an override without definitions as it was (pinned)" do
        klass = triage_class do
          hypothesis "x", raises: :feedback
          window ends_at: "2999-01-01"
          challenger(traffic_percent: 50) { output_schema_override { string :priority, enum: %w[low high] } }
        end

        expect(klass.squishling_experiments.values.first.fingerprint).to eq("eb5bb4b2d669")
      end
    end

    it "holds the method's own implementation on the challenger arm to the champion's rules" do
      klass = triage_class do
        hypothesis "A third level helps", raises: :feedback
        window ends_at: "2999-01-01"
        challenger traffic_percent: 50 do
          output_schema_override { string :priority, enum: %w[high low] }
        end
      end
      klass.define_method(:call) { |text:| { priority: text } }

      expect(forced(klass) { klass.call(text: "medium") }.priority).to eq("medium")
      expect(agent.exposures).to be_empty
    end

    it "holds a challenger's implementation to the challenger's rules too" do
      klass = triage_class do
        hypothesis "x", lowers: :latency
        window ends_at: "2999-01-01"
        challenger traffic_percent: 50, implementation: :alt do
          output_schema_override { string :priority, enum: %w[low high] }
        end
      end
      klass.define_method(:call) { |text:| { priority: text } }
      klass.define_method(:alt) { |text:| { priority: text } }

      expect(forced(klass, :champion) { klass.call(text: "urgent") }.priority).to eq("urgent")
      expect(forced(klass) { klass.call(text: "high") }.priority).to eq("high")
      expect(forced(klass) { klass.call(text: "urgent") }.priority).to eq("urgent") # the champion, after a revert
      expect(agent.exposures.last.facts.to_h).to include(reverted: true, error: "Squishling::InvalidOutputError")
    end

    it "holds neither the override class nor its rules in a cached Schema, so a reloaded class can be collected" do
      rule = ->(value, **) { "bad" unless value == "x" }
      override = Squishling::FieldValidation.create { string :priority, validate: rule }
      schema = Squishling::Schema.for(Squishling::FieldValidation.create { string :priority })

      changed = schema.with_overrides(override, "Triage#call")

      held = [schema, changed].flat_map do |each|
        each.instance_variables.map do |name|
          each.instance_variable_get(name)
        end
      end
      expect(held.none? { |value| value.equal?(rule) || value.equal?(override) }).to be(true)
      expect(schema.instance_variable_get(:@overridden)).to be_a(ObjectSpace::WeakKeyMap)
      expect(changed.field_validators).to eq(priority: rule)
    end

    it "replaces a redeclared field's validate: rule, keeps the others, and builds each override once" do
      own = ->(value, **) { "must not be x" if value == "x" }
      own.define_singleton_method(:description) { "Never x." }
      theirs = ->(value, **) { "must not be y" if value == "y" }
      # Kept in a variable because a Schema holds its class, and so the class's rules, only weakly.
      source = Squishling::FieldValidation.create do
        string :priority, validate: own, description: "Old."
        string :team, validate: own
      end
      schema = Squishling::Schema.for(source)
      override = Squishling::FieldValidation.create { string :priority, validate: theirs, description: "New." }

      changed = schema.with_overrides(override, "Triage#call")

      expect(changed.llm_schema.dig("schema", "properties", "priority", "description")).to eq("New.")
      expect(changed.field_validators).to eq(priority: theirs, team: own)
      expect(schema.field_validators).to eq(priority: own, team: own)
      expect(changed.result_class).to equal(schema.result_class)
      expect(schema.with_overrides(override, "Triage#call")).to equal(changed)
    end

    it "shows a judge the schema the challenger's samples were sent" do
      klass = triage_class do
        hypothesis "x", lowers: :corrections
        window ends_at: "2999-01-01"
        challenger traffic_percent: 50 do
          output_schema_override { string :priority, description: "One of low, medium, high." }
        end
      end
      klass.squishling(harness: { type: :judged_squishsum, judge: { model: "jev", type: :judgment } })
      stub_llm_chats([{ "priority" => "low" }], [{ "priority" => "high" }])
      calls = stub_judgment({ choice: :a, probabilities: { a: 0.9, b: 0.1 } })

      expect(forced(klass) { klass.call(text: "x") }.priority).to eq("low")
      expect(sole(calls)[:input][:output_schema].dig("properties", "priority", "description"))
        .to eq("One of low, medium, high.")
    end

    it "uses the challenger's purpose, adapter, and params" do
      klass = triage_class do
        hypothesis "x", raises: :feedback
        window ends_at: "2999-01-01"
        challenger traffic_percent: 50, purpose: "Triage it carefully.", model: "haiku", adapter: :fast,
          params: { temperature: 0.2 }
      end
      chats = stub_llm({ "priority" => "low" })
      Squishling.config.adapters = { fast: fake_adapter }

      forced(klass) { klass.call(text: "x") }

      expect(sole(chats).instructions).to start_with("Triage it carefully.")
      expect(sole(chats).params).to include(temperature: 0.2)
      expect(sole(agent.calls).adapter).to eq(:fast)
    end

    it "is not an exposure when the method's implementation answers and only settings differ" do
      klass = triage_class(&haiku_only)
      klass.define_method(:call) { |text:| { priority: text } }

      expect(forced(klass) { klass.call(text: "low") }.priority).to eq("low")
      expect(agent.exposures).to be_empty
    end

    it "counts a hand-off to the model as an exposure, unless squish!'s own arguments replace every change" do
      klass = triage_class(&haiku_only)
      klass.define_method(:call) { |model: nil, **| model ? squish!(model:) : squish! }
      answer_by_model("haiku" => { "priority" => "low" }, "opus" => { "priority" => "high" })

      forced(klass) { klass.call(text: "x") }
      2.times { forced(klass) { klass.call(text: "x", model: "opus") } }

      expect(sole(agent.exposures).facts.squished).to be(true)
      expect(log.string.scan("squish!'s own arguments replace everything the challenger changes").size).to eq(1)
    end

    # A hand-off with squish!'s own arguments is the same call on both arms only when they replace every setting the
    # challenger changes; otherwise the challenger still makes a difference, and the call is an exposure.
    describe "a hand-off with squish!'s own arguments" do
      let(:covered_notice) { "squish!'s own arguments replace everything the challenger changes" }

      # Hands a call to the model on the challenger arm with squish!'s overrides, expecting the model's answer back.
      # Returns the chats and the exposures.
      def hand_off(overrides, **changes, &override)
        klass = triage_class do
          hypothesis "x", lowers: :cost
          window ends_at: "2999-01-01"
          challenger(traffic_percent: 50, **changes, &override)
        end
        klass.define_method(:call) { |**| squish!(**overrides) }
        chats = stub_llm({ "priority" => "low" })

        expect(forced(klass) { klass.call(text: "x") }.priority).to eq("low")
        [chats, agent.exposures]
      end

      {
        same: {
          "params: all of the challenger's keys" => [
            { params: { temperature: 0.5, top_p: 0.4 } }, { params: { temperature: 0.2, top_p: 0.9 } }
          ],
          "params: a String replacing a Symbol" => [
            { params: { "temperature" => 0.5 } }, { params: { temperature: 0.2 } }
          ],
          "params: a Symbol unsetting a String" => [
            { params: { temperature: nil } }, { params: { "temperature" => 0.2 } }
          ],
          "purpose:, which replaces the challenger's" => [{ purpose: "Mine." }, { purpose: "Theirs." }],
          "an escalation:, when the challenger changes the model" => [
            { escalation: [{ model: "opus" }] }, { model: "haiku" }
          ],
          "a model:, when the challenger changes the model and its adapter" => [
            { model: "opus" }, { model: "haiku", adapter: :fast }
          ],
          "a model: and every param the challenger changes" => [
            { model: "opus", params: { temperature: 0.5 } }, { model: "haiku", params: { temperature: 0.2 } }
          ],
          "a model:, when the challenger declares params: nil" => [
            { model: "opus", params: { temperature: 0.5 } }, { model: "haiku", params: nil }
          ]
        },
        exposure: {
          "params: only some of the challenger's keys" => [
            { params: { temperature: 0.5 } }, { params: { temperature: 0.2, top_p: 0.9 } }
          ],
          "params: other keys than the challenger's" => [{ params: { top_p: 0.4 } }, { params: { temperature: 0.2 } }],
          "no params: at all" => [{}, { params: { temperature: 0.2 } }],
          "a nil model:, which replaces nothing" => [{ model: nil }, { model: "haiku" }],
          "a model:, when the challenger changes only the purpose" => [{ model: "opus" }, { purpose: "Theirs." }],
          "a model:, when the challenger changes the model and its params" => [
            { model: "opus" }, { model: "haiku", params: { temperature: 0.2 } }
          ]
        }
      }.each do |outcome, cases|
        cases.each do |what, (overrides, challenger)|
          it "#{outcome == :same ? 'is not' : 'is'} an exposure with #{what}" do
            Squishling.config.adapters = { fast: fake_adapter } # for the rows whose challenger names adapter: :fast

            chats, exposures = hand_off(overrides, **challenger)

            expect(chats.size).to eq(1) # the call went to the model either way
            if outcome == :same
              expect(exposures).to be_empty
              expect(log.string).to include(covered_notice)
            else
              expect(sole(exposures).facts.squished).to be(true)
              expect(log.string).not_to include(covered_notice)
            end
          end
        end
      end

      it "falls back without repeating the request for an equivalent param key", :aggregate_failures do
        klass = triage_class do
          hypothesis "x", lowers: :cost
          window ends_at: "2999-01-01"
          challenger traffic_percent: 50, params: { temperature: 0.2 }
        end
        klass.define_method(:call) { |**| squish!(params: { "temperature" => 0.5 }) }
        klass.squish_fallback { |_error, **| { priority: "fallback" } }
        chats = stub_llm(Squishling::LLMError.new("down"), { "priority" => "second" })

        answer = forced(klass) { klass.call(text: "x") }

        expect(chats.map(&:params)).to eq([{ temperature: 0.5 }])
        expect(answer.priority).to eq("fallback")
        expect(agent.exposures).to be_empty
        expect(log.string).to include(covered_notice)
      end

      [["an Array", %w[secret-value], "Array"], ["a String", "secret-value", "String"]].each do |what, params, name|
        it "refuses #{what} for params: as squish! does, without echoing it", :aggregate_failures do
          klass = triage_class do
            hypothesis "x", lowers: :cost
            window ends_at: "2999-01-01"
            challenger traffic_percent: 50, params: { temperature: 0.2 }
          end
          klass.define_method(:call) { |**| squish!(params:) }
          chats = stub_llm({ "priority" => "low" })

          expect { forced(klass) { klass.call(text: "x") } }.to raise_error(
            Squishling::ConfigurationError, /\A\S+#call squish! params must be a Hash, got #{name}\z/
          )
          expect(chats).to be_empty
        end
      end

      it "adds squish!'s append_to_purpose sections to the challenger's, so it is still an exposure" do
        chats, exposures = hand_off({ append_to_purpose: "From squish!." }, append_to_purpose: "From the challenger.")

        expect(sole(exposures).facts.squished).to be(true)
        expect(sole(chats).instructions).to include("From the challenger.").and include("From squish!.")
        expect(log.string).not_to include(covered_notice)
      end

      it "is still an exposure when the challenger also redeclares the output schema's fields" do
        chats, exposures = hand_off({ model: "opus" }, model: "haiku") do
          output_schema_override { string :priority, description: "low, medium, high" }
        end

        expect(sole(exposures).facts.squished).to be(true)
        expect(sole(chats).schema.to_s).to include("low, medium, high")
        expect(log.string).not_to include(covered_notice)
      end

      it "keeps the challenger's params the call didn't replace" do
        chats, = hand_off({ params: { temperature: 0.5 } }, params: { temperature: 0.2, top_p: 0.9 })

        expect(sole(chats).params).to include(temperature: 0.5, top_p: 0.9)
      end

      it "is still an exposure with arguments:, even when squish! covers every other setting the challenger changes" do
        chats, exposures = hand_off({ model: "opus" }, model: "haiku",
          arguments: { text: ->(value, **) { value.upcase } })

        expect(sole(exposures).facts.squished).to be(true)
        expect(log.string).not_to include(covered_notice)
        expect(JSON.parse(sole(chats).messages.first).dig("arguments", "text")).to eq("X")
      end

      it "is still covered by squish! when the call doesn't pass the argument an arguments: transform names" do
        chats, exposures = hand_off({ model: "opus" }, model: "haiku",
          arguments: { hint: ->(value, **) { value.upcase } })

        expect(exposures).to be_empty
        expect(log.string).to include(covered_notice)
        expect(JSON.parse(sole(chats).messages.first)["arguments"]).to eq("text" => "x")
      end
    end

    it "runs a squish: rule, counting only the calls the two arms route differently" do
      klass = triage_class do
        hypothesis "The model handles DHL", holds: :feedback
        window ends_at: "2999-01-01"
        challenger traffic_percent: 50, squish: ->(carrier:, **) { carrier != "ups" }
      end
      klass.squish_when { |carrier:, **| !%w[ups dhl].include?(carrier) }
      klass.define_method(:call) { |carrier:| { priority: "parsed-#{carrier}" } }
      stub_llm({ "priority" => "squished" }, { "priority" => "squished" })

      answers = %w[ups dhl acme].map { |carrier| forced(klass) { klass.call(carrier:).priority } }

      expect(answers).to eq(%w[parsed-ups squished squished])
      exposure = sole(agent.exposures)
      expect(exposure.facts.squished).to be(true)
    end

    it "counts no difference when a built-in champion guard and the challenger's squish: true both route to the LLM" do
      klass = triage_class do
        hypothesis "x", holds: :feedback
        window ends_at: "2999-01-01"
        challenger traffic_percent: 50, squish: true
      end
      klass.squish_when Squishling::Guards.unrecognized_lines(:text, known: /\Ax/)
      klass.define_method(:call) { |text:| { priority: text } }
      stub_llm({ "priority" => "squished" })

      expect(forced(klass) { klass.call(text: "y") }.priority).to eq("squished")
      expect(agent.exposures).to be_empty
    end

    it "routes every call with squish: true or false" do
      klass = triage_class do
        hypothesis "x", holds: :feedback
        window ends_at: "2999-01-01"
        challenger traffic_percent: 50, squish: false
      end
      klass.squish_when { true }
      klass.define_method(:call) { |text:| { priority: text } }

      expect(forced(klass) { klass.call(text: "ruby") }.priority).to eq("ruby")
      expect(sole(agent.exposures).facts.squished).to be(false)
    end

    it "runs the implementation: method with the call's arguments and block" do
      klass = triage_class do
        hypothesis "The streaming parser is faster", lowers: :latency
        window ends_at: "2999-01-01"
        challenger traffic_percent: 50, implementation: :call_streaming
      end
      klass.define_method(:call) { |text, &block| { priority: "old #{text} #{block&.call}" } }
      klass.define_method(:call_streaming) { |text, &block| { priority: "new #{text} #{block&.call}" } }
      klass.send(:private, :call_streaming)

      expect(forced(klass) { klass.call("x") { "!" } }.priority).to eq("new x !")
      expect(forced(klass, :champion) { klass.call("x") { "!" } }.priority).to eq("old x !")
      expect(agent.exposures.map(&:arm)).to eq(%i[challenger champion])
      expect(agent.exposures.map { |exposure| exposure.facts.squished }).to eq([false, false])
    end

    it "keeps the outermost call's arm through recursion, reporting one exposure" do
      klass = triage_class(&haiku_only)
      klass.define_method(:call) do |depth:|
        depth.zero? ? squish! : { priority: call(depth: depth - 1).priority }
      end
      answer_by_model("haiku" => { "priority" => "low" })

      expect(forced(klass) { klass.call(depth: 2) }.priority).to eq("low")
      exposure = sole(agent.exposures)
      expect(exposure.arm).to eq(:challenger)
      expect(exposure.facts.squished).to be(false) # the outer call's implementation answered
      expect(exposure.request_ids).to eq(["#{exposure.call_id}.1"])
      expect(exposure.accepted_request_id).to be_nil
      expect(agent.calls.map { |call| [call.arm, call.call_id] }).to eq([[:challenger, exposure.call_id]])
    end
  end

  describe "when the challenger fails" do
    def transforming(&transform)
      triage_class do
        hypothesis "x", lowers: :latency
        window ends_at: "2999-01-01"
        challenger traffic_percent: 50, arguments: { text: transform }
      end
    end

    def reject_bad(klass)
      klass.squish_sanitize do |value:, reject:, **|
        value.is_a?(String) && value.end_with?("-bad") ? reject.call("no") : value
      end
    end

    def forced(klass, &)
      Squishling::Experiment.forcing(klass, :haiku, :challenger, &)
    end

    it "lets the champion answer, and reports a loss with the error's message" do
      klass = triage_class(&haiku_only)
      answer_by_model("haiku" => { "priority" => 1 }, "sonnet" => { "priority" => "high" })
      squawked = []
      Squishling.config.squawk = ->(metadata:, **) { squawked << metadata }

      result = Squishling.with_call_id("t1") { forced(klass) { klass.call(text: "x") } }

      expect(result.priority).to eq("high")
      exposure = sole(agent.exposures)
      expect(exposure.arm).to eq(:challenger)
      expect(exposure.request_ids).to eq(%w[t1.1 t1.2])
      expect(exposure.loss_request_id).to eq("t1.1")
      expect(exposure.accepted_request_id).to eq("t1.2")
      expect(exposure.facts.to_h).to include(reverted: true, squished: true, attempts: 2,
        error: "Squishling::InvalidOutputError")
      expect(exposure.facts.error_message).to include("priority")
      expect(agent.calls.map(&:arm)).to eq(%i[challenger champion])
      expect(squawked.map { |metadata| metadata.slice(:arm, :rescued) })
        .to eq([{ arm: :challenger, rescued: false }, { arm: :champion, rescued: true }])
      expect(log.string).to include("Triage#call/haiku: the challenger failed (Squishling::InvalidOutputError)")
    end

    it "clears the handle's accepted request when the challenger's answer is dropped" do
      klass = triage_class do
        hypothesis "x", lowers: :latency
        window ends_at: "2999-01-01"
        challenger traffic_percent: 50, implementation: :alt, revert_on: [ArgumentError]
      end
      klass.define_method(:call) { |text:| { priority: "champion #{text}" } }
      klass.define_method(:alt) do |text:|
        squish!
        raise ArgumentError, "after the hand-off #{text}"
      end
      answer_by_model("sonnet" => { "priority" => "low" })

      handle = nil
      result = Squishling.with_call_id("abc") do |given|
        handle = given
        forced(klass) { klass.call(text: "x") }
      end

      expect(result.priority).to eq("champion x")
      expect(handle.accepted_request_id).to be_nil
      expect(sole(agent.exposures).loss_request_id).to eq("abc.1")
    end

    it "reverts to the champion when an arguments: transform raises a revert_on: error" do
      klass = triage_class do
        hypothesis "x", lowers: :latency
        window ends_at: "2999-01-01"
        challenger traffic_percent: 50, revert_on: [ArgumentError],
          arguments: { text: ->(value, **) { raise ArgumentError, "boom #{value}" } }
      end
      answer_by_model("sonnet" => { "priority" => "champion-answer" })

      expect(forced(klass) { klass.call(text: "x") }.priority).to eq("champion-answer")
      expect(sole(agent.exposures).facts.to_h).to include(reverted: true, error: "ArgumentError")
    end

    describe "when an arguments: transform's output is refused by the input pipeline" do
      def sent_texts(chats) = chats.map { |chat| JSON.parse(chat.messages.first).dig("arguments", "text") }

      it "reverts to the champion when a sanitizer rejects what the transform returned" do
        klass = transforming { |value, **| "#{value}-bad" }
        reject_bad(klass)
        chats = stub_llm({ "priority" => "high" })

        result = Squishling.with_call_id("t1") { forced(klass) { klass.call(text: "x") } }

        expect(result.priority).to eq("high")
        expect(sent_texts(chats)).to eq(["x"])
        exposure = sole(agent.exposures)
        expect(exposure.arm).to eq(:challenger)
        expect(exposure.request_ids).to eq(%w[t1.1])
        expect(exposure.loss_request_id).to be_nil
        expect(exposure.accepted_request_id).to eq("t1.1")
        expect(exposure.facts.to_h).to include(reverted: true, squished: true, attempts: 1,
          error: "Squishling::InputRejectedError")
        expect(exposure.facts.error_message).to include("no")
        expect(agent.calls.map(&:arm)).to eq([:champion])
        expect(log.string).to include("Triage#call/haiku: the challenger failed (Squishling::InputRejectedError)")
      end

      it "tags the champion's request as the rescue after a refused transform" do
        klass = transforming { |value, **| "#{value}-bad" }
        reject_bad(klass)
        stub_llm({ "priority" => "high" })
        squawked = []
        Squishling.config.squawk = ->(metadata:, **) { squawked << metadata }

        forced(klass) { klass.call(text: "x") }

        expect(squawked.map { |metadata| metadata.slice(:arm, :rescued) }).to eq([{ arm: :champion, rescued: true }])
      end

      it "reverts to the champion when the transform returns an object that isn't plain data" do
        klass = transforming { |_value, **| Object.new }
        chats = stub_llm({ "priority" => "high" })

        result = forced(klass) { klass.call(text: "x") }

        expect(result.priority).to eq("high")
        expect(sent_texts(chats)).to eq(["x"])
        expect(sole(agent.exposures).facts.to_h).to include(reverted: true, error: "Squishling::ConfigurationError")
      end

      it "reverts when the transform returns a value nested too deeply" do
        klass = transforming { |_value, **| (1..150).reduce("leaf") { |nested, _| [nested] } }
        chats = stub_llm({ "priority" => "high" })

        expect(forced(klass) { klass.call(text: "x") }.priority).to eq("high")
        expect(sent_texts(chats)).to eq(["x"])
        expect(sole(agent.exposures).facts.to_h).to include(reverted: true, error: "Squishling::InputRejectedError")
      end

      it "doesn't hide a refusal the champion's own inputs hit too" do
        klass = transforming { |value, **| value.upcase }
        klass.squish_sanitize { |value:, reject:, **| value.is_a?(String) ? reject.call("no strings") : value }
        chats = stub_llm({ "priority" => "high" })

        expect { forced(klass) { klass.call(text: "x") } }
          .to raise_error(Squishling::InputRejectedError, /no strings/)
        expect(chats).to be_empty
      end

      it "doesn't hide a ConfigurationError for an input the transform didn't touch" do
        klass = transforming { |value, **| value.upcase }
        stub_llm({ "priority" => "high" })

        expect { forced(klass) { klass.call(text: "x", other: Object.new) } }
          .to raise_error(Squishling::ConfigurationError)
      end

      it "doesn't hide a ConfigurationError a sanitizer raises" do
        klass = transforming { |value, **| value.upcase }
        klass.squish_sanitize { |value:, **| value.is_a?(String) ? raise(Squishling::ConfigurationError, "bad sanitizer") : value }
        stub_llm({ "priority" => "high" })

        expect { forced(klass) { klass.call(text: "x") } }
          .to raise_error(Squishling::ConfigurationError, "bad sanitizer")
      end

      it "doesn't revert for a call that leaves out the argument the transform names" do
        klass = triage_class do
          hypothesis "x", lowers: :latency
          window ends_at: "2999-01-01"
          challenger traffic_percent: 50, model: "haiku", arguments: { hint: ->(value, **) { value.upcase } }
        end
        klass.squish_sanitize { |value:, reject:, **| value == "x" ? reject.call("no x") : value }
        stub_llm({ "priority" => "high" })

        expect { forced(klass) { klass.call(text: "x") } }.to raise_error(Squishling::InputRejectedError, /no x/)
      end

      it "doesn't revert a nested call's refusal, which belongs to the outermost call" do
        klass = triage_class do
          hypothesis "x", lowers: :latency
          window ends_at: "2999-01-01"
          challenger traffic_percent: 50, implementation: :alt, arguments: { text: ->(_value, **) { Object.new } }
        end
        klass.squish_when { |n: 0, **| n == 1 }
        klass.define_method(:call) { |text:, n: 0| { priority: "champion #{text} #{n}" } }
        klass.define_method(:alt) { |text:, n: 0| call(text:, n: n + 1) }
        stub_llm({ "priority" => "high" })

        expect { forced(klass) { klass.call(text: "x") } }.to raise_error(Squishling::ConfigurationError)
        expect(sole(agent.exposures).facts.reverted).to be(false)
      end

      it "doesn't revert a setup mistake that has nothing to do with the arguments" do
        klass = triage_class do
          hypothesis "x", lowers: :latency
          window ends_at: "2999-01-01"
          challenger traffic_percent: 50, model: "haiku", adapter: :nonexistent,
            arguments: { text: ->(value, **) { value.upcase } }
        end
        stub_llm({ "priority" => "high" })

        expect { forced(klass) { klass.call(text: "x") } }.to raise_error(Squishling::ConfigurationError)
      end
    end

    describe "when an arguments: transform changes its value in place" do
      it "leaves the caller's string alone, and sends the champion's retry the original" do
        klass = transforming { |value, **| value.upcase! }
        chats = stub_llm({ "priority" => 1 }, { "priority" => "high" }) # the first reply is invalid output
        text = +"abc"

        result = forced(klass) { klass.call(text:) }

        expect(result.priority).to eq("high")
        expect(text).to eq("abc")
        expect(chats.map { |chat| JSON.parse(chat.messages.first).dig("arguments", "text") }).to eq(%w[ABC abc])
        expect(sole(agent.exposures).facts.reverted).to be(true)
      end

      it "leaves the caller's nested arrays, hashes, and sets alone, and sees them as one copy" do
        klass = transforming do |value, **inputs|
          value[:list] << "added"
          value[:set] << 3
          value[:nested][:name].upcase!
          inputs[:text][:list] << "again"
          value.merge(same: value.equal?(inputs[:text]))
        end
        chats = stub_llm({ "priority" => "low" })
        text = { list: ["a"], set: Set[1], nested: { name: +"n" } }

        forced(klass) { klass.call(text:) }

        expect(text).to eq(list: ["a"], set: Set[1], nested: { name: "n" })
        sent = JSON.parse(chats.first.messages.first).dig("arguments", "text")
        expect(sent).to eq("list" => %w[a added again], "set" => [1, 3], "nested" => { "name" => "N" }, "same" => true)
      end

      it "gives every transform its own copy of the inputs" do
        klass = triage_class do
          hypothesis "x", lowers: :latency
          window ends_at: "2999-01-01"
          challenger traffic_percent: 50, arguments: {
            text: lambda { |value, **inputs|
              inputs[:hint] << "!"
              value
            },
            hint: ->(value, **) { value.dup << "?" }
          }
        end
        chats = stub_llm({ "priority" => "low" })
        hint = +"h"

        forced(klass) { klass.call(text: "x", hint:) }

        expect(hint).to eq("h")
        expect(JSON.parse(chats.first.messages.first)["arguments"]).to eq("text" => "x", "hint" => "h?")
      end
    end

    it "propagates an arguments: transform's error like any other, when it isn't revert_on:" do
      klass = triage_class do
        hypothesis "x", lowers: :latency
        window ends_at: "2999-01-01"
        challenger traffic_percent: 50, arguments: { text: ->(value, **) { raise ArgumentError, "boom #{value}" } }
      end

      expect { forced(klass) { klass.call(text: "x") } }.to raise_error(ArgumentError, "boom x")
    end

    it "gives the champion's error no cause from the challenger's" do
      champion_bug = Class.new(StandardError)
      klass = triage_class do
        hypothesis "x", lowers: :latency
        window ends_at: "2999-01-01"
        challenger traffic_percent: 50, implementation: :alt, revert_on: [ArgumentError]
      end
      klass.define_method(:call) { |**| raise champion_bug, "champion broke" }
      klass.define_method(:alt) { |**| raise ArgumentError, "challenger broke" }

      expect { forced(klass) { klass.call(text: "x") } }.to raise_error(champion_bug) do |error|
        expect(error.cause).to be_nil
      end
    end

    it "reports fallback only when squish_fallback answered" do
      klass = triage_class(&haiku_only)
      klass.squish_fallback { |_error, **| raise KeyError, "no fallback today" }
      answer_by_model("haiku" => Squishling::LLMError.new("down"), "sonnet" => Squishling::LLMError.new("down"))

      expect { forced(klass) { klass.call(text: "x") } }.to raise_error(KeyError)
      expect(sole(agent.exposures).facts.to_h).to include(fallback: false, reverted: true)
    end

    it "falls back on a provider failure, and never runs squish_fallback for the challenger" do
      klass = triage_class(&haiku_only)
      fallbacks = []
      klass.squish_fallback do |error, **|
        fallbacks << error.class
        { priority: "fallback" }
      end
      answer_by_model("haiku" => Squishling::LLMError.new("down"), "sonnet" => Squishling::LLMError.new("down"))

      expect(forced(klass) { klass.call(text: "x") }.priority).to eq("fallback")
      expect(fallbacks).to eq([Squishling::LLMError])
      expect(sole(agent.exposures).facts.to_h).to include(reverted: true, fallback: true, squished: false,
        error: "Squishling::LLMError")
    end

    it "keeps squish_fallback for a call the arms answer the same way" do
      klass = triage_class do
        hypothesis "x", lowers: :latency
        window ends_at: "2999-01-01"
        challenger traffic_percent: 50, implementation: :alt
      end
      klass.squish_when { true }
      klass.define_method(:alt) { |text:| { priority: text } }
      klass.squish_fallback { |_error, **| { priority: "fallback" } }
      answer_by_model("sonnet" => Squishling::LLMError.new("down"))

      expect(forced(klass) { klass.call(text: "x") }.priority).to eq("fallback")
      expect(agent.exposures).to be_empty
    end

    it "runs a recursive call on the champion once the challenger has failed" do
      klass = triage_class do
        hypothesis "x", lowers: :latency
        window ends_at: "2999-01-01"
        challenger traffic_percent: 50, implementation: :alt, revert_on: [KeyError]
      end
      klass.define_method(:call) { |n:| n.zero? ? { priority: "champion" } : { priority: call(n: n - 1).priority } }
      klass.define_method(:alt) { |n:| n.zero? ? { priority: "alt" } : raise(KeyError, "alt broke") }

      expect(forced(klass) { klass.call(n: 1) }.priority).to eq("champion")
      expect(sole(agent.exposures).facts.reverted).to be(true)
    end

    it "raises the call's own error when the agent's experiment raises too, and logs the agent's" do
      klass = triage_class(&haiku_only)
      agent.define_singleton_method(:experiment) { |_exposure| raise IOError, "agent down" }
      answer_by_model("haiku" => Squishling::ConfigurationError.new("bad key"))

      expect { forced(klass) { klass.call(text: "x") } }.to raise_error(Squishling::ConfigurationError, "bad key")
      expect(log.string).to include("the outer-loop agent's experiment raised (IOError) while the call was failing")
    end

    it "lets the agent's own exception through when the call succeeded" do
      klass = triage_class(&haiku_only)
      agent.define_singleton_method(:experiment) { |_exposure| raise IOError, "agent down" }
      answer_by_model("haiku" => { "priority" => "low" })

      expect { forced(klass) { klass.call(text: "x") } }.to raise_error(IOError, "agent down")
    end

    it "raises a setup mistake instead of falling back" do
      klass = triage_class(&haiku_only)
      answer_by_model("haiku" => Squishling::ConfigurationError.new("bad key"))

      expect { forced(klass) { klass.call(text: "x") } }.to raise_error(Squishling::ConfigurationError, "bad key")
      expect(sole(agent.exposures).facts.to_h).to include(reverted: false, error: "Squishling::ConfigurationError",
        error_message: nil)
    end

    context "with an implementation: that raises" do
      let(:parse_error) { Class.new(StandardError) }

      def streaming_class(revert_on)
        error = parse_error
        klass = triage_class do
          hypothesis "x", lowers: :latency
          window ends_at: "2999-01-01"
          challenger traffic_percent: 50, implementation: :call_streaming, revert_on: revert_on.call(error)
        end
        klass.define_method(:call) { |text:| { priority: "old #{text}" } }
        klass.define_method(:call_streaming) { |text:| raise error, "can't read #{text}" }
        klass
      end

      it "lets a bug propagate when revert_on: doesn't name it" do
        klass = streaming_class(->(_) { [] })

        expect { forced(klass) { klass.call(text: "x") } }.to raise_error(parse_error, "can't read x")
        expect(sole(agent.exposures).facts.error).to eq(parse_error.name)
      end

      it "falls back on an error revert_on: names, or on any with StandardError" do
        [->(error) { [error] }, ->(_) { [StandardError] }].each do |names|
          klass = streaming_class(names)

          expect(forced(klass) { klass.call(text: "x") }.priority).to eq("old x")
        end
        expect(agent.exposures.map { |exposure| exposure.facts.error_message }).to eq([parse_error.to_s] * 2)
        expect(agent.exposures.map(&:loss_request_id)).to eq([nil, nil])
      end

      it "sends only the class of an error revert_on: names, never its message" do
        stub_const("ReadTimeout", parse_error)
        klass = streaming_class(->(error) { [error] })
        klass.define_method(:call_streaming) { |text:| raise ReadTimeout, "GET /accounts/#{text}?token=sk-secret-123" }

        expect(forced(klass) { klass.call(text: "acct-77") }.priority).to eq("old acct-77")

        facts = sole(agent.exposures).facts
        expect(facts.to_h).to include(reverted: true, error: "ReadTimeout", error_message: "ReadTimeout")
        expect(facts.to_h.values.join).not_to match(/sk-secret|acct-77/)
      end
    end

    it "tries squish_rescue first, on the challenger's settings" do
      parse_error = Class.new(StandardError)
      klass = triage_class(&haiku_only)
      klass.squish_rescue parse_error
      klass.define_method(:call) { |text:| raise parse_error, text }
      answer_by_model("haiku" => { "priority" => "rescued" })

      expect(forced(klass) { klass.call(text: "x") }.priority).to eq("rescued")
      expect(sole(agent.exposures).facts.reverted).to be(false)
    end

    it "cuts a long Squishling error message" do
      klass = triage_class do
        hypothesis "x", lowers: :latency
        window ends_at: "2999-01-01"
        challenger traffic_percent: 50, implementation: :other
      end
      klass.define_method(:call) { |text:| { priority: text } }
      klass.define_method(:other) { |**| raise Squishling::LLMError, "x" * 2_000 }

      forced(klass) { klass.call(text: "ok") }

      expect(sole(agent.exposures).facts.error_message).to eq("#{'x' * 999}…")
    end

    it "keeps a Squishling error's message, an LLMError's included" do
      klass = triage_class(&haiku_only)
      answer_by_model("haiku" => Squishling::LLMError.new("provider unavailable (HTTP 503)"),
        "sonnet" => { "priority" => "high" })

      expect(forced(klass) { klass.call(text: "x") }.priority).to eq("high")
      expect(sole(agent.exposures).facts.to_h).to include(error: "Squishling::LLMError",
        error_message: "provider unavailable (HTTP 503)")
    end
  end

  describe "an outer-loop agent without experiment" do
    it "is not asked" do
      plain = Object.new
      plain.define_singleton_method(:around) { |_call, &block| block.call }
      Squishling.config.outer_loop_agent = plain
      klass = triage_class(&haiku_only)
      answer_by_model("haiku" => { "priority" => "low" })

      expect(Squishling::Experiment.forcing(klass, :haiku, :challenger) { klass.call(text: "x").priority }).to eq("low")
    end
  end

  describe "Squishling.verify" do
    it "passes a sound experiment" do
      expect(Squishling.verify(triage_class(&haiku_only))).to be_ok
    end

    it "warns, without failing, about an experiment that has ended" do
      klass = triage_class do
        hypothesis "x", lowers: :cost
        window ends_at: "2000-01-01"
        challenger traffic_percent: 5, model: "haiku"
      end

      report = Squishling.verify(klass)

      expect(report).to be_ok
      expect(report.warnings.map(&:to_s)).to eq([
        "Triage squish_experiment :haiku: ended at 2000-01-01T00:00:00Z: every call gets the champion; make the " \
        "winner the method's declaration and delete the experiment"
      ])
      expect(report.to_s).to include("no problems found\nWarnings:\n  Triage squish_experiment :haiku: ended")
    end

    it "finds what the experiment can't run with" do
      klass = Class.new do
        include Squishling

        squishling model: "sonnet", apprentice_mode: true
        purpose "Triage."

        def self.to_s = "Triage"

        def call(text:) = { priority: text }
        def faster(body:) = { priority: body }

        squish_experiment :faster do
          hypothesis "x", lowers: :latency
          window ends_at: "2999-01-01"
          split_by :account_id
          challenger traffic_percent: 5, implementation: :faster, squish: ->(carrier:) { carrier } do
            output_schema_override { string :team, description: "x" }
          end
        end

        output_schema { string :priority } # after the experiment, so only verify can check the override
      end

      messages = Squishling.verify(klass).problems.map(&:message)

      expect(messages).to include(
        "runs apprentice mode too; a method uses one or the other",
        "split_by names :account_id, which is not an input of the method (inputs: text)",
        a_string_starting_with("challenger squish: requires carrier:"),
        "challenger implementation: faster requires body:, which the method doesn't take",
        "challenger implementation: faster doesn't accept text:, which the method takes (add **)",
        "challenger output_schema_override: the output schema has no field team"
      )
    end

    %i[public protected private].each do |visibility|
      it "accepts a #{visibility} Ruby replacement for a pure LLM method without running it during verification" do
        klass = triage_class do
          hypothesis "Ruby can answer locally", lowers: :cost
          window ends_at: "2999-01-01"
          challenger traffic_percent: 50, squish: false, implementation: :from_rules
        end
        calls = []
        klass.define_method(:from_rules) do
          calls << :from_rules
          { priority: "local" }
        end
        klass.send(visibility, :from_rules)

        report = Squishling.verify(klass)
        expect(calls).to be_empty
        answer = Squishling::Experiment.forcing(klass, :haiku, :challenger) { klass.call }
        expect(answer.priority).to eq("local")
        expect(answer.squished?).to be(false)
        expect(calls).to eq([:from_rules])
        expect(agent.calls).to be_empty
        expect(report.problems.map(&:message)).to be_empty
      end
    end

    it "does not count the pure LLM method's own wrapper as a Ruby replacement" do
      klass = triage_class do
        hypothesis "Ruby can answer locally", lowers: :cost
        window ends_at: "2999-01-01"
        challenger traffic_percent: 50, squish: false, implementation: :call
      end

      expect(Squishling.verify(klass).problems.map(&:message))
        .to include("challenger squish: false needs an implementation to run")
    end

    it "does not count an alias of the pure LLM method's wrapper as a Ruby replacement" do
      klass = triage_class do
        hypothesis "Ruby can answer locally", lowers: :cost
        window ends_at: "2999-01-01"
        challenger traffic_percent: 50, squish: false, implementation: :triage
      end
      klass.alias_method :triage, :call

      expect(Squishling.verify(klass).problems.map(&:message))
        .to include("challenger squish: false needs an implementation to run")
    end

    it "does not count an alias of an alias of the pure LLM method's wrapper as a Ruby replacement" do
      klass = triage_class do
        hypothesis "Ruby can answer locally", lowers: :cost
        window ends_at: "2999-01-01"
        challenger traffic_percent: 50, squish: false, implementation: :triage_again
      end
      klass.alias_method :triage, :call
      klass.alias_method :triage_again, :triage

      expect(Squishling.verify(klass).problems.map(&:message))
        .to include("challenger squish: false needs an implementation to run")
    end

    it "accepts an alias of an alias of an implemented squished method as a Ruby replacement" do
      klass = Class.new do
        include Squishling

        squishling model: "sonnet"
        purpose "Triage the ticket."
        output_schema { string :priority }
        squish :other, purpose: "Answer another way."
        def other = { priority: "ruby" }
        alias_method :first_alias, :other
        alias_method :second_alias, :first_alias

        squish_experiment :haiku, on: :other do
          hypothesis "Ruby can answer locally", lowers: :cost
          window ends_at: "2999-01-01"
          challenger traffic_percent: 50, squish: false, implementation: :second_alias
        end
      end

      expect(Squishling.verify(klass).problems.map(&:message))
        .not_to include("challenger squish: false needs an implementation to run")
    end

    it "flags an implemented method whose replacement is a pure LLM method" do
      klass = Class.new do
        include Squishling

        squishling model: "sonnet"
        purpose "Triage the ticket."
        output_schema { string :priority }
        squish :other, purpose: "Answer another way."
        def call = { priority: "ruby" }

        squish_experiment :haiku, on: :call do
          hypothesis "x", lowers: :cost
          window ends_at: "2999-01-01"
          challenger traffic_percent: 50, squish: false, implementation: :other
        end
      end

      expect(Squishling.verify(klass).problems.map(&:message))
        .to include("challenger squish: false needs an implementation to run")
    end

    it "reports, rather than raises, a wrapper copied from another class as the replacement" do
      other = Class.new do
        include Squishling

        squish :elsewhere, purpose: "Answer elsewhere."
      end
      klass = triage_class do
        hypothesis "Ruby can answer locally", lowers: :cost
        window ends_at: "2999-01-01"
        challenger traffic_percent: 50, squish: false, implementation: :foreign
      end
      klass.define_method(:foreign, other.instance_method(:elsewhere))

      expect(Squishling.verify(klass).problems.map(&:message))
        .to include("challenger squish: false needs an implementation to run")
    end

    it "accepts a Ruby replacement inherited from a superclass's module" do
      rules = Module.new { def from_rules = { priority: "local" } }
      klass = Class.new(Class.new { include rules }) do
        include Squishling

        squishling model: "sonnet"
        purpose "Triage the ticket."
        output_schema { string :priority }
        squish_experiment :haiku do
          hypothesis "Ruby can answer locally", lowers: :cost
          window ends_at: "2999-01-01"
          challenger traffic_percent: 50, squish: false, implementation: :from_rules
        end
      end

      expect(Squishling.verify(klass).problems.map(&:message)).to be_empty
      expect(Squishling::Experiment.forcing(klass, :haiku, :challenger) { klass.call }.priority).to eq("local")
    end

    it "accepts an alias of an implemented squished method as a Ruby replacement" do
      klass = Class.new do
        include Squishling

        squishling model: "sonnet"
        purpose "Triage the ticket."
        output_schema { string :priority }
        squish :ruled, purpose: "Answer by rule."
        def ruled = { priority: "ruled" }
        alias_method :ruled_alias, :ruled

        squish_experiment :haiku, on: :call do
          hypothesis "Ruby can answer locally", lowers: :cost
          window ends_at: "2999-01-01"
          challenger traffic_percent: 50, squish: false, implementation: :ruled_alias
        end
      end

      expect(Squishling.verify(klass).problems.map(&:message)).to be_empty
      expect(Squishling::Experiment.forcing(klass, :haiku, :challenger) { klass.call }.priority).to eq("ruled")
    end

    it "does not count another pure LLM method as a Ruby replacement" do
      klass = Class.new do
        include Squishling

        squishling model: "sonnet"
        purpose "Triage the ticket."
        output_schema { string :priority }
        squish :other, purpose: "Answer another way."

        squish_experiment :haiku, on: :call do
          hypothesis "Ruby can answer locally", lowers: :cost
          window ends_at: "2999-01-01"
          challenger traffic_percent: 50, squish: false, implementation: :other
        end
      end

      expect(Squishling.verify(klass).problems.map(&:message))
        .to include("challenger squish: false needs an implementation to run")
    end

    it "finds an implementation: the class doesn't define, and squish: false with no implementation" do
      klass = triage_class do
        hypothesis "x", lowers: :latency
        window ends_at: "2999-01-01"
        challenger traffic_percent: 5, implementation: :nope, squish: false
      end

      expect(Squishling.verify(klass).problems.map(&:message)).to include(
        "challenger squish: false needs an implementation to run",
        "challenger implementation: names :nope, which the class doesn't define"
      )
    end

    it "finds an implementation: that needs more positional arguments than the method takes" do
      klass = triage_class do
        hypothesis "x", lowers: :latency
        window ends_at: "2999-01-01"
        challenger traffic_percent: 5, implementation: :other
      end
      klass.define_method(:call) { |text| { priority: text } }
      klass.define_method(:other) { |text, extra| { priority: text + extra } }

      expect(Squishling.verify(klass).problems.map(&:message))
        .to include("challenger implementation: other requires 2 positional argument(s), but the method takes 1")
    end

    it "finds an experiment that needs on:, names a method that isn't squished, or doubles up" do
      klass = Class.new do
        include Squishling

        squishling model: "sonnet"
        purpose "Triage."

        def self.to_s = "Carrier"

        squish(:status) { string :status }
        squish(:customs) { string :code }
      end
      body = proc do
        hypothesis "x", lowers: :cost
        window ends_at: "2999-01-01"
        challenger traffic_percent: 5, model: "haiku"
      end
      klass.squish_experiment(:unaimed, &body)
      klass.squish_experiment(:nowhere, on: :ghost, &body)

      problems = Squishling.verify(klass).problems.map(&:to_s)

      expect(problems).to include(
        "Carrier squish_experiment :unaimed: needs on: to name its method (the class has 2 squished methods: " \
        "status, customs)",
        "Carrier squish_experiment :nowhere: on: names :ghost, which is not a squished method"
      )

      single = triage_class(&haiku_only)
      single.squish_experiment(:twice, on: :call, &body)
      expect(Squishling.verify(single).problems.map(&:message))
        .to include("tests call, which already has an experiment; a method runs one experiment at a time")
    end

    it "checks the challenger's settings as a call resolves them" do
      klass = triage_class do
        hypothesis "x", lowers: :cost
        window ends_at: "2999-01-01"
        challenger traffic_percent: 5, model: "haiku", adapter: :missing
      end

      problems = Squishling.verify(klass).problems

      expect(problems.map(&:label)).to include("Triage#call/haiku challenger")
    end

    it "passes an output_schema_override that redeclares a field of the method's schema with its type" do
      klass = triage_class do
        hypothesis "x", lowers: :corrections
        window ends_at: "2999-01-01"
        challenger(traffic_percent: 5) { output_schema_override { string :priority, description: "low, medium, high" } }
      end

      expect(Squishling.verify(klass).problems).to be_empty
    end

    describe "a split_by rule" do
      def problems_for_split(rule)
        klass = triage_class do
          hypothesis "x", lowers: :cost
          window ends_at: "2999-01-01"
          split_by rule
          challenger traffic_percent: 5, model: "haiku"
        end
        klass.define_method(:call) { |text:| { priority: text } }
        Squishling.verify(klass).problems
      end

      it "passes when it takes the method's inputs" do
        expect(problems_for_split(->(text:) { text })).to be_empty
      end

      it "is reported when it requires a keyword the method doesn't take" do
        problems = problems_for_split(->(text:, account_id:) { [text, account_id] })

        expect(problems.map(&:to_s)).to eq([
          "Triage#call/haiku: split_by requires account_id:, which is not an input of the method"
        ])
      end

      it "is reported when it doesn't accept an input the method takes" do
        problems = problems_for_split(->(account_id: nil) { account_id })

        expect(problems.map(&:message)).to eq([
          "split_by doesn't accept text:, which the method takes as input when a caller passes it (add **)"
        ])
      end
    end

    it "reports a challenger that no longer resolves, under the experiment, without hiding the other classes" do
      mine = Class.new(Squishling::Harness::Base) { def call(run, **) = run.escalate }
      Squishling.register_harness(:mine, mine)
      klass = triage_class do
        hypothesis "x", lowers: :cost
        window ends_at: "2999-01-01"
        challenger traffic_percent: 5, harness: { type: :mine }
      end
      Squishling.reset_harnesses! # the harness the challenger named is gone by the time it is verified

      report = Squishling.verify(klass, triage_class(&haiku_only))

      expect(report.problems.map(&:to_s)).to eq([
        "Triage squish_experiment :haiku: Triage#call challenger: unknown harness :mine " \
        "(use escalation, squishsum, judged_squishsum)"
      ])
    end
  end
end
