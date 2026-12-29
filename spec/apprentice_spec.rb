# frozen_string_literal: true

require "logger"
require "squishling/testing"

RSpec.describe "Squishling apprentice mode" do
  let(:reports) { [] }
  let(:recorder) { ->(**report) { reports << report } }
  let(:klass) do
    hook = recorder
    Class.new do
      include Squishling

      squishling model: "test-model", apprentice_mode: { report: hook }
      purpose "Classify the ticket."
      output_schema do
        string :priority
      end

      def self.to_s = "Triage"

      def call(text:)
        { priority: text.include?("down") ? "high" : "low" }
      end
    end
  end

  let(:high) { { "priority" => "high" } }
  let(:low) { { "priority" => "low" } }

  # The one item of a list that should hold exactly one.
  def sole(list)
    expect(list.size).to eq(1)
    list.first
  end

  describe "a call" do
    it "returns the hardened result and reports the LLM's alongside it, matched" do
      chats = stub_llm(high)

      result = klass.call(text: "site down")

      expect(result.priority).to eq("high")
      expect(result.squished?).to be(false)
      expect(chats.size).to eq(1)
      report = sole(reports)
      expect(report[:ruby]).to equal(result)
      expect(report[:llm].priority).to eq("high")
      expect(report[:llm].squished?).to be(true)
      expect(report).to include(match: true, error: nil, inputs: { text: "site down" })
      metadata = report[:metadata]
      expect(metadata).to include(label: "Triage#call", request_id: "#{metadata[:call_id]}.1")
      expect(metadata[:call_id]).to match(/\A\h{8}-/)
      expect(metadata[:ruby_seconds]).to be_a(Float)
      expect(metadata[:llm_seconds]).to be_a(Float)
    end

    it "reports the request id when the LLM's result is nil (a nullable schema)" do
      nullable = Class.new do
        include Squishling

        hook = nil
        squishling model: "test-model", apprentice_mode: { report: ->(**report) { hook&.call(report) } }
        purpose "A note, or nothing."
        output_schema({ "type" => %w[string null] })
        define_singleton_method(:capture) { |callable| hook = callable }
        def self.to_s = "Noter"
        def call = "ruby"
      end
      nullable.capture(->(report) { reports << report })
      stub_llm("null")

      expect(nullable.call).to eq("ruby")

      metadata = sole(reports)[:metadata]
      expect(sole(reports)).to include(llm: nil, match: false)
      expect(metadata[:request_id]).to eq("#{metadata[:call_id]}.1")
    end

    it "reports no request id when the run failed after an earlier sample produced a nil" do
      hook = recorder
      nullable = Class.new do
        include Squishling

        squishling harness: :squishsum, escalation: [{ model: "test-model", attempts: 1 }],
          apprentice_mode: { report: hook }
        purpose "A note, or nothing."
        output_schema({ "type" => %w[string null] })
        def self.to_s = "Noter"
        def call = "ruby"
      end
      stub_llm_chats(["null"], [Squishling::LLMError.new("boom")])

      expect(nullable.call).to eq("ruby")

      report = sole(reports)
      expect(report).to include(llm: nil, match: nil)
      expect(report[:error]).to be_a(Squishling::LLMError)
      expect(report[:metadata][:request_id]).to be_nil
    end

    it "reports a mismatch, and still returns the hardened result" do
      stub_llm(low)

      expect(klass.call(text: "site down").priority).to eq("high")
      expect(sole(reports)).to include(match: false, error: nil)
      expect(sole(reports)[:llm].priority).to eq("low")
    end

    it "compares with compare:, evaluated against the instance with both results and the inputs" do
      klass.class_eval { def strict? = false }
      klass.squishling(apprentice_mode: {
        report: recorder,
        compare: ->(ruby, llm, text:) { strict? ? ruby == llm : [ruby.priority, llm.priority, text].size == 3 }
      })
      stub_llm(low)

      klass.call(text: "site down")

      expect(sole(reports)[:match]).to be(true)
    end

    it "runs only on the calls when: picks, evaluated against the instance with the inputs" do
      klass.squishling(apprentice_mode: { report: recorder, when: ->(text:) { text.start_with?("shadow") && ready? } })
      klass.class_eval { def ready? = true }
      chats = stub_llm(high)

      klass.call(text: "site down")
      klass.call(text: "shadow: site down")

      expect(chats.size).to eq(1)
      expect(reports.map { |report| report[:inputs] }).to eq([{ text: "shadow: site down" }])
    end

    it "returns the hardened result and still reports when it is data JSON can't hold" do
      reported = []
      nan = Class.new do
        include Squishling

        squishling model: "test-model", apprentice_mode: { report: ->(**report) { reported << report } }
        purpose "Measure the ticket."

        def self.to_s = "Measure"

        def call(text:) = text.empty? ? 0.0 : Float::NAN
      end
      stub_llm(low)

      expect(nan.call(text: "site down")).to be_nan
      expect(reported.size).to eq(1)
    end

    it "gets the reports the hook names, and only those" do
      seen = []
      klass.squishling(apprentice_mode: { report: ->(match:, metadata:) { seen << [match, metadata[:label]] } })
      stub_llm(high)

      klass.call(text: "site down")

      expect(seen).to eq([[true, "Triage#call"]])
    end

    it "marks the shadow run's attempts in squawk" do
      squawked = []
      Squishling.configure { |c| c.squawk = ->(metadata:, **) { squawked << metadata } }
      stub_llm(high)

      klass.call(text: "site down")

      expect(sole(squawked)).to include(apprentice: true, call_id: sole(reports)[:metadata][:call_id])
    end

    it "doesn't run the LLM when squish_when already sent the call there" do
      klass.squish_when { |text:| text.include?("?") }
      chats = stub_llm(high)

      expect(klass.call(text: "?").priority).to eq("high")
      expect(chats.size).to eq(1)
      expect(reports).to be_empty
    end

    it "doesn't run the LLM after squish! handed the call over" do
      klass.define_method(:call) { |**| squish! }
      chats = stub_llm(high)

      expect(klass.call(text: "x").squished?).to be(true)
      expect(chats.size).to eq(1)
      expect(reports).to be_empty
    end

    it "doesn't run the LLM when the implementation raises" do
      klass.define_method(:call) { |text:| raise ArgumentError, "bad #{text}" }
      chats = stub_llm(high)

      expect { klass.call(text: "x") }.to raise_error(ArgumentError, "bad x")
      expect(chats).to be_empty
      expect(reports).to be_empty
    end

    it "shadows a recursive method once, for the outermost call" do
      counter = squishling_class do
        squishling model: "test-model", purpose: "Count down."
        output_schema { integer :n }
        def call(n:) = n.zero? ? { n: 0 } : { n: call(n: n - 1).n + 1 }
      end
      counter.squishling(apprentice_mode: { report: recorder })
      chats = stub_llm({ "n" => 3 })

      expect(counter.call(n: 3).n).to eq(3)
      expect(chats.size).to eq(1)
      expect(sole(reports)).to include(match: true, inputs: { n: 3 })
    end

    it "doesn't shadow the calls the method makes to itself from the LLM path" do
      klass.purpose { "Classify. Example: #{call(text: 'down').priority}" }
      chats = stub_llm(high)

      klass.call(text: "site down")

      expect(chats.size).to eq(1)
      expect(reports.size).to eq(1)
    end

    it "builds the request before the caller moves on, so later changes to the instance aren't sent" do
      jobs = []
      Squishling.configure { |c| c.apprentice_runner = ->(job) { jobs << job } }
      klass.squish_context :account
      klass.attr_accessor :account
      triage = klass.new.tap { |instance| instance.account = "acme" }
      stub_llm(high)

      triage.call(text: "site down")
      triage.account = "changed"
      expect(reports).to be_empty
      jobs.each(&:call)

      expect(JSON.parse(sole(fake_adapter.chats).transcript.first[:content])["context"]).to eq("account" => "acme")
      expect(sole(reports)[:match]).to be(true)
    end
  end

  describe "a shadow run that fails" do
    it "reports an invalid output and doesn't use squish_fallback" do
      fallbacks = []
      klass.squish_fallback { |error, **| (fallbacks << error) && { priority: "fallback" } }
      stub_llm({ "priority" => 1 })

      expect(klass.call(text: "site down").priority).to eq("high")
      expect(sole(reports)).to include(llm: nil, match: nil)
      expect(sole(reports)[:error]).to be_a(Squishling::InvalidOutputError)
      expect(sole(reports)[:metadata]).to include(request_id: nil, call_id: a_string_matching(/\A\h{8}-/))
      expect(fallbacks).to be_empty
    end

    it "reports a provider failure" do
      stub_llm(Squishling::LLMError.new("rate limited"))

      expect(klass.call(text: "site down").priority).to eq("high")
      expect(sole(reports)[:error]).to be_a(Squishling::LLMError)
    end

    it "reports a setup mistake rather than raising it" do
      klass.purpose ""
      chats = stub_llm(high)

      expect(klass.call(text: "site down").priority).to eq("high")
      expect(sole(reports)[:error]).to be_a(Squishling::ConfigurationError)
      expect(sole(reports)[:metadata]).to include(call_id: nil, request_id: nil, llm_seconds: nil)
      expect(chats).to be_empty
    end

    it "reports an exception from when:" do
      klass.squishling(apprentice_mode: { report: recorder, when: ->(**) { raise KeyError, "no sampler" } })

      expect(klass.call(text: "site down").priority).to eq("high")
      expect(sole(reports)[:error]).to be_a(KeyError)
    end

    it "reports a NotImplementedError from compare:, which isn't a StandardError" do
      klass.squishling(apprentice_mode: { report: recorder, compare: ->(*, **) { raise NotImplementedError, "todo" } })
      stub_llm(high)

      expect(klass.call(text: "site down").priority).to eq("high")
      expect(sole(reports)[:error]).to be_a(NotImplementedError)
    end

    it "reports an exception from compare:, with the LLM's result" do
      klass.squishling(apprentice_mode: { report: recorder, compare: ->(*, **) { raise ZeroDivisionError } })
      stub_llm(high)

      expect(klass.call(text: "site down").priority).to eq("high")
      expect(sole(reports)).to include(match: nil)
      expect(sole(reports)[:llm].priority).to eq("high")
      expect(sole(reports)[:error]).to be_a(ZeroDivisionError)
    end

    it "logs the failure without the model's output" do
      io = StringIO.new
      Squishling.configure { |c| c.logger = Logger.new(io) }
      stub_llm({ "priority" => "SECRET_OUTPUT_1" })
      klass.squishling(output_schema: { type: "object", properties: { priority: { enum: %w[high low] } },
                                        required: ["priority"], additionalProperties: false })

      klass.call(text: "site down")

      expect(io.string).to include("Triage#call apprentice LLM run failed: Squishling::InvalidOutputError")
      expect(io.string).not_to include("SECRET_OUTPUT_1")
    end

    it "logs only the class of an exception from the developer's code, whose message may quote the model's output" do
      io = StringIO.new
      Squishling.configure { |c| c.logger = Logger.new(io) }
      klass.squishling(apprentice_mode: {
        report: recorder, compare: ->(_ruby, llm, **) { Integer(llm.priority) }
      })
      stub_llm({ "priority" => "SECRET_OUTPUT_3" })

      expect(klass.call(text: "site down").priority).to eq("high")
      expect(io.string).to include("Triage#call apprentice LLM run failed: ArgumentError")
      expect(io.string).not_to include("SECRET_OUTPUT_3")
      expect(sole(reports)[:error].message).to include("SECRET_OUTPUT_3")
    end

    it "names an anonymous exception class in the log" do
      io = StringIO.new
      Squishling.configure { |c| c.logger = Logger.new(io) }
      anonymous = Class.new(StandardError)
      klass.squishling(apprentice_mode: { report: recorder, when: ->(**) { raise anonymous } })

      klass.call(text: "site down")

      expect(io.string).to include("apprentice LLM run failed: #<Class:0x")
    end

    it "lets the report hook's own exception reach the caller on the inline runner" do
      klass.squishling(apprentice_mode: { report: ->(**) { raise IOError, "stats down" } })
      stub_llm(high)

      expect { klass.call(text: "site down") }.to raise_error(IOError, "stats down")
    end

    it "marks the shadow run's requests in Squishling::Testing" do
      adapter = Squishling::Testing.install { |script| script.step.reply(priority: "low") }

      expect(klass.call(text: "site down").priority).to eq("high")
      expect(adapter.requests.map(&:apprentice?)).to eq([true])
      expect(sole(reports)[:match]).to be(false)
    ensure
      Squishling::Testing.reset!
    end

    it "keeps a held error for a later drain while runs are still pending" do
      error = Squishling::Testing::UnscriptedRequestError.new("unscripted")
      pending = true
      runner = Object.new.tap do |object|
        object.define_singleton_method(:call) { |_job| nil }
        object.define_singleton_method(:drain) { |**| !pending }
      end
      Squishling.configure { |c| c.apprentice_runner = runner }
      Squishling::Apprentice.hold(error)

      expect(Squishling::Apprentice.drain(timeout: 0)).to be(false)
      pending = false
      expect { Squishling::Apprentice.drain }.to raise_error(error)
    end

    it "holds a test's setup mistake from a background run for drain, and Testing.reset! raises it" do
      jobs = []
      Squishling.configure { |c| c.apprentice_runner = ->(job) { jobs << job } }
      Squishling::Testing.install

      expect(klass.call(text: "site down").priority).to eq("high")
      sole(jobs).call

      expect(reports).to be_empty
      expect { Squishling::Testing.reset! }.to raise_error(Squishling::Testing::UnscriptedRequestError)
      expect(Squishling::Apprentice.drain).to be(true)
    end

    it "lets a test's setup mistake through (an unscripted request)" do
      Squishling::Testing.install

      expect { klass.call(text: "site down") }.to raise_error(Squishling::Testing::UnscriptedRequestError)
    ensure
      Squishling::Testing.reset!
    end
  end

  describe "declaring" do
    it "turns off for a method with false, and merges a method's settings over the class's" do
      klass.squish :quiet, apprentice_mode: false do
        string :priority
      end
      klass.squish :sampled, apprentice_mode: { when: ->(**) { false } } do
        string :priority
      end
      klass.define_method(:quiet) { { priority: "low" } }
      klass.define_method(:sampled) { { priority: "low" } }

      expect(klass.squishling_definition(:quiet).apprentice).to be_nil
      expect(klass.squishling_definition(:sampled).apprentice.keys).to contain_exactly(:report, :when)
      expect(klass.squishling_definition(:call).apprentice.keys).to eq([:report])
    end

    it "turns on for one method of a class without it" do
      plain = squishling_class do
        squishling model: "test-model", purpose: "Classify."
        squish :call, apprentice_mode: true do
          string :priority
        end
        def call = { priority: "low" }
      end
      Squishling.configure { |c| c.apprentice_report = ->(**report) { reports << report } }
      stub_llm(low)

      plain.call

      expect(sole(reports)[:match]).to be(true)
    end

    it "inherits the configured report for report: nil" do
      Squishling.configure { |c| c.apprentice_report = ->(**report) { reports << report } }
      klass.squishling(apprentice_mode: { report: nil, when: nil })
      stub_llm(high)

      klass.call(text: "site down")

      expect(sole(reports)[:match]).to be(true)
    end

    it "uses the configured report, which a class's report: false silences" do
      Squishling.configure { |c| c.apprentice_report = ->(**report) { reports << report } }
      klass.squishling(apprentice_mode: true)
      stub_llm(high, high)

      klass.call(text: "site down")
      klass.squishling(apprentice_mode: { report: false })
      klass.call(text: "site down")

      expect(reports.size).to eq(1)
      expect(fake_adapter.chats.size).to eq(2)
    end

    it "is inherited, and a subclass's false turns it off" do
      child = Class.new(klass) { squishling apprentice_mode: false }
      stub_llm(high)

      expect(Class.new(klass).squishling_definition(:call).apprentice).not_to be_nil
      expect(child.squishling_definition(:call).apprentice).to be_nil
    end

    it "rejects a mistake at setup" do
      expect { klass.squishling(apprentice_mode: { sample: 0.1 }) }
        .to raise_error(Squishling::ConfigurationError, /apprentice_mode: unknown key\(s\) :sample/)
      expect { klass.squishling(apprentice_mode: { when: 0.1 }) }
        .to raise_error(Squishling::ConfigurationError, /apprentice_mode when: must be a Proc/)
      expect { klass.squishling(apprentice_mode: { report: ->(output) {} }) }
        .to raise_error(Squishling::ConfigurationError, /report is called with keywords \(ruby:, llm:/)
      expect { klass.squishling(apprentice_mode: { report: ->(verdict:) {} }) }
        .to raise_error(Squishling::ConfigurationError, /report requires unknown keyword\(s\) verdict/)
      expect { klass.squishling(apprentice_mode: { report_baseline_output: "no" }) }
        .to raise_error(Squishling::ConfigurationError,
          /report_baseline_output: must be true or false, got an instance of String/)
      expect { klass.squishling(apprentice_mode: { goal: :accuracy }) }
        .to raise_error(Squishling::ConfigurationError, "Triage apprentice_mode goal: must be a String, got :accuracy")
      expect { klass.squishling(apprentice_mode: { goal: "  " }) }
        .to raise_error(Squishling::ConfigurationError, /apprentice_mode goal: is blank/)
      expect { klass.squish(:other, apprentice_mode: { goal: "x" * 2_001 }) }
        .to raise_error(Squishling::ConfigurationError,
          "Triage squish apprentice_mode goal: must be at most 2000 characters, got 2001")
      expect { klass.squishling(apprentice_mode: "yes") }
        .to raise_error(Squishling::ConfigurationError, /apprentice_mode must be true, false, or a Hash/)
      expect { klass.squish(:other, apprentice_mode: :on) }
        .to raise_error(Squishling::ConfigurationError, /squish apprentice_mode must be/)
      expect { Squishling.configure { |c| c.apprentice_report = Object.new } }
        .to raise_error(Squishling::ConfigurationError, /apprentice_report must respond to call/)
      expect { Squishling.configure { |c| c.apprentice_runner = :sidekiq } }
        .to raise_error(Squishling::ConfigurationError, /apprentice_runner must be :inline or :thread/)
    end
  end

  describe "the runner" do
    it "hands a callable runner the job, which runs the shadow when it is called" do
      jobs = []
      Squishling.configure { |c| c.apprentice_runner = ->(job) { jobs << job } }
      chats = stub_llm(high)

      expect(klass.call(text: "site down").priority).to eq("high")
      expect(chats).to be_empty
      sole(jobs).call

      expect(chats.size).to eq(1)
      expect(sole(reports)[:match]).to be(true)
    end

    it "logs the report hook's exception on a background runner, as there is no caller to raise to" do
      io = StringIO.new
      jobs = []
      Squishling.configure do |c|
        c.logger = Logger.new(io)
        c.apprentice_runner = ->(job) { jobs << job }
      end
      klass.squishling(apprentice_mode: { report: ->(**) { raise IOError, "stats down" } })
      stub_llm(high)

      klass.call(text: "site down")
      expect { sole(jobs).call }.not_to raise_error

      expect(io.string).to include("Triage#call apprentice report failed: IOError")
      expect(io.string).not_to include("stats down")
    end

    it "runs off the caller's thread with :thread, and drains" do
      threads = []
      klass.squishling(apprentice_mode: { report: ->(**) { threads << Thread.current } })
      Squishling.configure { |c| c.apprentice_runner = :thread }
      stub_llm(high)

      expect(klass.call(text: "site down").priority).to eq("high")
      expect(Squishling::Apprentice.drain(timeout: 5)).to be(true)

      expect(sole(threads)).not_to equal(Thread.current)
    end

    it "compares against a copy of the hardened result, which the caller may change once the call returns" do
      tagger = squishling_class do
        squishling model: "test-model", purpose: "Tag."
        output_schema { array :tags, of: :string }
        def call = { tags: ["a"] }
      end
      jobs = []
      tagger.squishling(apprentice_mode: { report: recorder })
      Squishling.configure { |c| c.apprentice_runner = ->(job) { jobs << job } }
      stub_llm({ "tags" => ["a"] })

      result = tagger.call
      result.tags << "changed by the caller"
      sole(jobs).call

      expect(sole(reports)).to include(match: true)
      expect(sole(reports)[:ruby].tags).to eq(["a"])
    end

    describe "the inputs, which the caller may change once the call returns" do
      let(:seen) { {} }
      let(:jobs) { [] }
      let(:tagger) do
        seen = self.seen
        squishling_class do
          recorded = ->(tags:, **) { (seen[:include_when] = tags.dup) && true }
          squishling purpose: "Tag.", output_schema: { type: "object", properties: { n: { type: "integer" } },
                                                       required: ["n"], additionalProperties: false },
            escalation: [{ model: "test-model", include_when: recorded }]
          squish_validate { |_result, tags:, **| (seen[:validate] = tags.dup) && true }
          def call(tags:, meta:) = { n: tags.size + meta[:extra].size }
        end
      end

      before do
        seen = self.seen
        tagger.squishling(apprentice_mode: {
          report: recorder,
          compare: ->(_ruby, _llm, tags:, **) { (seen[:compare] = tags.dup) && true }
        })
        Squishling.configure { |c| c.apprentice_runner = ->(job) { jobs << job } }
        stub_llm({ "n" => 3 })
      end

      it "hands compare:, squish_validate, include_when:, and the report a copy, all the way down" do
        tags = ["a"]
        meta = { extra: ["x"], label: +"first" }
        tagger.call(tags:, meta:)
        tags << "changed by the caller"
        meta[:extra] << "changed"
        meta[:label] << " and changed"
        sole(jobs).call

        expect(seen).to eq(include_when: ["a"], validate: ["a"], compare: ["a"])
        expect(sole(reports)[:inputs]).to eq(tags: ["a"], meta: { extra: ["x"], label: "first" })
      end

      it "copies a Set too" do
        labels = Set.new(["x"])
        tagger.call(tags: ["a"], meta: { extra: [], labels: })
        labels << "changed by the caller"
        sole(jobs).call

        expect(sole(reports)[:inputs][:meta][:labels]).to eq(Set.new(["x"]))
      end

      it "refuses an input nested past JSON's limit as the pipeline does, not with a stack overflow" do
        deep = []
        150.times { deep = [deep] }

        expect(tagger.call(tags: deep, meta: { extra: [] }).n).to eq(1)
        sole(jobs).call

        expect(sole(reports)[:error]).to be_a(Squishling::InputRejectedError)
      end

      it "keeps a container that holds itself as one, and shares what isn't plain data" do
        loop = []
        loop << loop
        image = Squishling::Image.new(data: "\x89PNG\r\n\x1A\n#{'x' * 20}".b)
        tagger.call(tags: loop, meta: { extra: [image] })
        sole(jobs).call

        inputs = sole(reports)[:inputs]
        expect(inputs[:tags].first).to equal(inputs[:tags])
        expect(inputs[:tags]).not_to equal(loop)
        expect(inputs[:meta][:extra].first).to equal(image)
      end

      it "doesn't copy them on the inline runner, where the call waits for the run" do
        Squishling.configure { |c| c.apprentice_runner = :inline }
        tags = ["a"]
        tagger.call(tags:, meta: { extra: [] })

        expect(sole(reports)[:inputs][:tags]).to equal(tags)
      end
    end

    it "keeps a failure before the request, and its report, off the caller's thread" do
      jobs = []
      Squishling.configure { |c| c.apprentice_runner = ->(job) { jobs << job } }
      klass.squishling(apprentice_mode: { when: ->(**) { raise KeyError }, report: lambda { |error:, **|
        raise IOError, error.class.name
      } })

      expect(klass.call(text: "site down").priority).to eq("high")
      expect { sole(jobs).call }.not_to raise_error
    end

    it "drops the run, logged, when the runner refuses the job, and still returns the hardened result" do
      io = StringIO.new
      Squishling.configure do |c|
        c.logger = Logger.new(io)
        c.apprentice_runner = ->(_job) { raise ThreadError, "pool full" }
      end

      expect(klass.call(text: "site down").priority).to eq("high")
      expect(io.string).to include("Triage#call apprentice run dropped: the runner raised ThreadError")
    end

    it "fails Testing.reset! when background runs are still pending" do
      runner = Object.new.tap do |object|
        object.define_singleton_method(:call) { |_job| nil }
        object.define_singleton_method(:drain) { |timeout:| timeout.nil? }
      end
      Squishling.configure { |c| c.apprentice_runner = runner }
      real = FakeAdapter.new
      Squishling.configure { |c| c.adapter = real }
      Squishling::Testing.install

      expect { Squishling::Testing.reset! }.to raise_error(Squishling::Testing::SetupError, /still pending/)
      expect(Squishling.config.adapter).to be_a(Squishling::Testing::ForbiddenAdapter)
      expect(Squishling.config.adapter_override).to be_a(Squishling::Testing::ForbiddenAdapter)

      runner.define_singleton_method(:drain) { |**| true }
      Squishling::Testing.reset!
      expect(Squishling.config.adapter).to equal(real)
    end

    it "has nothing to drain inline" do
      expect(Squishling::Apprentice.drain).to be(true)
    end
  end

  describe "an outer-loop agent that takes reviews" do
    let(:reviews) { [] }
    let(:agent) do
      log = reviews
      Object.new.tap do |agent|
        agent.define_singleton_method(:around) { |_call, &block| block.call }
        agent.define_singleton_method(:apprentice) { |review| log << review }
      end
    end

    before { Squishling.configure { |c| c.outer_loop_agent = agent } }

    it "is told the hardened result and the verdict, never the model's output" do
      stub_llm({ "priority" => "low" })

      klass.call(text: "site down")

      review = sole(reviews)
      expect(review).to have_attributes(label: "Triage#call", ruby: { "priority" => "high" }, match: false, error: nil,
        call_id: sole(reports)[:metadata][:call_id], request_id: sole(reports)[:metadata][:request_id])
      expect(review.to_h.inspect).not_to include("low")
    end

    it "is told when the shadow run failed" do
      stub_llm(Squishling::LLMError.new("rate limited"))

      klass.call(text: "site down")

      expect(sole(reviews)).to have_attributes(match: nil, request_id: nil, error: Squishling::LLMError)
    end

    it "is told only the class of an error that carries the model's output" do
      stub_llm({ "priority" => "SECRET_OUTPUT_2" }.merge("extra" => 1))

      klass.call(text: "site down")

      expect(sole(reviews).error).to eq(Squishling::InvalidOutputError)
      expect(sole(reviews).to_h.inspect).not_to include("SECRET_OUTPUT_2")
    end
  end

  describe "the experiment tags" do
    include Squishling::Testing::RSpec

    let(:calls) { [] }

    before do
      log = calls
      Squishling.configure do |c|
        c.outer_loop_agent = Object.new.tap do |agent|
          agent.define_singleton_method(:around) { |call, &block| block.call.tap { log << call } }
        end
      end
    end

    it "tags an apprentice's requests as its own arm, and leaves a served call untagged" do
      klass.squish_when { |text:| text.start_with?("?") }
      llm = fake_squishling do |script|
        script.apprentice.reply(priority: "high")
        script.step(:any).reply(priority: "low")
      end
      squawked = []
      Squishling.config.squawk = ->(metadata:, **) { squawked << metadata }

      klass.call(text: "site down")
      klass.call(text: "? served by the LLM")

      shadow, served = calls
      fingerprint = klass.squishling_definition(:call).apprentice_tags[:fingerprint]
      expect(fingerprint).to match(/\A\h{12}\z/)
      expect(shadow).to have_attributes(apprentice: true, experiment: "Triage#call:apprentice", arm: :apprentice,
        fingerprint:)
      expect(served).to have_attributes(apprentice: false, experiment: nil, arm: nil, fingerprint: nil)
      expect(squawked.first).to include(experiment: "Triage#call:apprentice", arm: :apprentice, fingerprint:,
        rescued: false)
      expect(squawked.last).not_to include(:experiment, :arm, :fingerprint)
      expect(llm.requests_for(arm: :apprentice).size).to eq(1)
    end

    it "gives the same configuration the same fingerprint, whatever the class" do
      twin = Class.new do
        include Squishling

        squishling model: "test-model", apprentice_mode: true
        purpose "Classify the ticket."
        output_schema do
          string :priority
        end

        def self.to_s = "OtherTriage"

        def call(text:) = { priority: text }
      end
      fingerprint = klass.squishling_definition(:call).apprentice_tags[:fingerprint]

      expect(twin.squishling_definition(:call).apprentice_tags[:fingerprint]).to eq(fingerprint)
      expect(klass.squishling_definition(:call).for_apprentice.experiment_tags).to eq(
        experiment: "Triage#call:apprentice", arm: :apprentice, fingerprint:, rescued: false
      )
      expect(klass.squishling_definition(:call).experiment_tags).to eq({})
    end

    it "builds the fingerprint only for a call when: picks, and keeps an error building it from the caller" do
      klass.squishling(params: { temperature: Float::NAN }) # JSON can't digest it
      klass.squishling(apprentice_mode: { when: ->(text:) { text.include?("shadow") }, report: recorder })
      forbid_provider_calls!

      expect(klass.call(text: "site down").priority).to eq("high")
      expect(reports).to be_empty
      expect(klass.call(text: "shadow: site down").priority).to eq("high")
      expect(sole(reports)[:error]).to be_a(JSON::GeneratorError)
    end

    it "changes the fingerprint with which method's source append_to_purpose sends" do
      rules = Class.new do
        def self.first_rule = "first"
        def self.second_rule = "second"
      end
      klass.append_to_purpose rules.method(:first_rule)
      before = klass.squishling_definition(:call).apprentice_tags[:fingerprint]

      klass.append_to_purpose false, rules.method(:second_rule)

      expect(klass.squishling_definition(:call).apprentice_tags[:fingerprint]).not_to eq(before)
    end

    {
      "the model" => ->(klass) { klass.squishling(model: "other-model") },
      "the escalation" => ->(klass) { klass.squishling(escalation: ["test-model", "other-model"]) },
      "the provider" => ->(klass) { klass.squishling(model: "test-model", provider: :anthropic) },
      "the harness" => ->(klass) { klass.squishling(harness: :squishsum) },
      "the harness's options" => lambda { |klass|
        klass.squishling(harness: { type: :squishsum, compare: ->(first, second, **) { first == second } })
      },
      "the params" => ->(klass) { klass.squishling(params: { temperature: 0 }) },
      "the prompt caching" => ->(klass) { klass.squishling(cache: false) },
      "the token budget" => ->(klass) { klass.squishling(max_total_output_tokens: 500) },
      "the purpose" => ->(klass) { klass.purpose "Classify the ticket, carefully." },
      "append_to_purpose" => ->(klass) { klass.append_to_purpose "Answer in English." },
      "the output schema" => ->(klass) { klass.output_schema { string :priority, description: "low or high" } },
      "a field's validate: rule" => lambda { |klass|
        klass.output_schema { string :priority, validate: ->(value) { "unknown" unless %w[low high].include?(value) } }
      },
      "squish_validate" => ->(klass) { klass.squish_validate { |_result| nil } },
      "the squish_context names" => ->(klass) { klass.squish_context :tier },
      "a sanitizer" => ->(klass) { klass.squish_sanitize { |value:, **| value } }
    }.each do |what, change|
      it "changes the fingerprint with #{what}" do
        before = klass.squishling_definition(:call).apprentice_tags[:fingerprint]

        change.call(klass)

        expect(klass.squishling_definition(:call).apprentice_tags[:fingerprint]).not_to eq(before)
      end
    end
  end

  describe "the review" do
    include Squishling::Testing::RSpec

    let(:reviews) { [] }

    before do
      log = reviews
      Squishling.configure do |c|
        c.outer_loop_agent = Object.new.tap do |agent|
          agent.define_singleton_method(:around) { |_call, &block| block.call }
          agent.define_singleton_method(:apprentice) { |review| log << review }
        end
      end
    end

    it "carries the hardened result, unless a method's report_baseline_output: false keeps it in" do
      klass.class_eval do
        squish :quiet, apprentice_mode: { report_baseline_output: false }
        def quiet(text:) = { priority: text.include?("down") ? "high" : "low" }
      end
      fake_squishling { |script| script.apprentice.reply(priority: "low") }

      klass.call(text: "site down")
      klass.new.quiet(text: "site down")

      shared, withheld = reviews
      expect(shared).to have_attributes(ruby: high, match: false, report_baseline_output: true)
      expect(withheld).to have_attributes(ruby: nil, match: false, report_baseline_output: false)
      expect(sole(reports.select { |report| report[:metadata][:label] == "Triage#quiet" })[:ruby].priority)
        .to eq("high")
    end

    # [config.apprentice_report_baseline_output, the class's, the method's] => whether the review carries the result
    {
      [true, nil, nil] => true,
      [false, nil, nil] => false,
      [true, false, nil] => false,
      [false, true, nil] => true,
      [true, nil, false] => false,
      [false, nil, true] => true,
      [true, false, true] => true,
      [false, true, false] => false
    }.each do |(global, class_level, method_level), shared|
      it "#{shared ? 'shares' : 'keeps'} the hardened result with config #{global}, class #{class_level.inspect}, " \
         "method #{method_level.inspect}" do
        Squishling.configure { |c| c.apprentice_report_baseline_output = global }
        klass.squishling(apprentice_mode: { report_baseline_output: class_level })
        klass.class_eval do
          squish :ranked, apprentice_mode: { report_baseline_output: method_level }
          def ranked(text:) = { priority: text.include?("down") ? "high" : "low" }
        end
        fake_squishling { |script| script.apprentice.reply(priority: "low") }

        klass.call(text: "site down")
        klass.new.ranked(text: "site down")

        on_class, on_method = reviews
        expect(on_class).to have_attributes(label: "Triage#call", ruby: (high if [class_level, global].compact.first),
          report_baseline_output: [class_level, global].compact.first)
        expect(on_method).to have_attributes(label: "Triage#ranked", ruby: (high if shared),
          report_baseline_output: shared)
      end
    end

    it "carries the goal:, the method's over the class's, and none where no level declares one" do
      klass.squishling(apprentice_mode: { goal: "  Replace Ruby triage if the model agrees on urgent tickets. " })
      klass.class_eval do
        squish :ranked, apprentice_mode: { goal: "Rank like the Ruby ranker." }
        squish :plain, apprentice_mode: { when: ->(**) { true } }
        def ranked(text:) = { priority: text }
        def plain(text:) = { priority: text }
      end
      # A subclass's own apprentice_mode: replaces its parent's Hash, goal: included.
      bare = Class.new(klass) { squishling apprentice_mode: true }
      fake_squishling { |script| script.apprentice.reply(priority: "low") }

      klass.call(text: "site down")
      klass.new.ranked(text: "site down")
      klass.new.plain(text: "site down")
      bare.call(text: "site down")

      expect(reviews.map(&:goal)).to eq([
        "Replace Ruby triage if the model agrees on urgent tickets.", "Rank like the Ruby ranker.",
        "Replace Ruby triage if the model agrees on urgent tickets.", nil
      ])
    end

    it "leaves the goal: out of the fingerprint, so editing it doesn't start a new shadow test" do
      fingerprint = -> { klass.squishling_definition(:call).apprentice_tags[:fingerprint] }
      before = fingerprint.call

      klass.squishling(apprentice_mode: { goal: "Decide whether the model can replace the Ruby triage." })
      expect(fingerprint.call).to eq(before)
      klass.squishling(apprentice_mode: { goal: "A reworded goal." })
      expect(fingerprint.call).to eq(before)
    end

    it "takes only true or false for config.apprentice_report_baseline_output, and defaults to true" do
      expect(Squishling.config.apprentice_report_baseline_output).to be(true)
      expect { Squishling.configure { |c| c.apprentice_report_baseline_output = nil } }
        .to raise_error(Squishling::ConfigurationError, /apprentice_report_baseline_output must be true or false/)
    end

    {
      "a model" => [{ model: "other-model" }, { "model" => "other-model" }],
      "an escalation" => [{ escalation: ["test-model", "other-model"] },
                          { "escalation" => [{ "model" => "test-model", "attempts" => 1, "forward_rejected" => true },
                                             { "model" => "other-model", "attempts" => 1,
                                               "forward_rejected" => true }] }],
      "a provider" => [{ model: "test-model", provider: :anthropic },
                       { "model" => "test-model", "provider" => "anthropic" }],
      "a harness" => [{ model: "test-model", harness: :squishsum },
                      { "model" => "test-model", "harness" => "squishsum" }],
      "params" => [{ model: "test-model", params: { temperature: 0 } },
                   { "model" => "test-model", "params" => { "temperature" => 0 } }]
    }.each do |what, (configuration, settings)|
      it "summarizes #{what} in its settings" do
        klass.squishling(**configuration)

        expect(klass.squishling_definition(:call).apprentice_settings).to eq(settings)
      end
    end

    it "leaves the default path out of its settings" do
      bare = Class.new do
        include Squishling

        squishling apprentice_mode: true
        output_schema { string :priority }
        def call(text:) = { priority: text }
      end

      expect(bare.squishling_definition(:call).apprentice_settings).to eq({})
    end
  end

  describe "key: and the outcome" do
    include Squishling::Testing::RSpec

    let(:matcher) do
      Class.new do
        include Squishling

        squishling model: "test-model", apprentice_mode: { key: lambda(&:item_id) }
        purpose "Match the line to a ledger item."
        output_schema do
          optional(:item_id) { string }
          string :note
        end

        def self.to_s = "LineMatcher"

        def call(line:)
          { item_id: line.start_with?("known") ? "item-1" : nil, note: "ruby" }
        end
      end
    end

    def shadow(line, reply)
      fake_squishling { |script| script.apprentice.reply(**reply) }
      capture = with_apprentice { matcher.call(line:) }
      sole(capture.reports)
    end

    {
      same: ["known line", { item_id: "item-1", note: "llm" }, true],
      both_empty: ["unknown line", { item_id: nil, note: "llm" }, true],
      baseline_only: ["known line", { item_id: "  ", note: "llm" }, false],
      apprentice_only: ["unknown line", { item_id: "item-9", note: "llm" }, false],
      different: ["known line", { item_id: "item-2", note: "llm" }, false]
    }.each do |outcome, (line, reply, match)|
      it "classifies a shadow run as #{outcome}, and compares the answers, not the whole results" do
        report = shadow(line, reply)

        expect(report).to have_attributes(outcome:, match:, error: nil)
      end
    end

    it "classifies a failed shadow run as apprentice_error, with no match" do
      fake_squishling { |script| script.apprentice.fail(:server_error) }

      capture = with_apprentice { expect(matcher.call(line: "known line").item_id).to eq("item-1") }

      expect(sole(capture.reports)).to have_attributes(outcome: :apprentice_error, match: nil)
      expect(sole(capture.reports).error).to be_a(Squishling::LLMError)
    end

    it "reports a key: that raises as apprentice_error, never to the caller" do
      matcher.squishling(apprentice_mode: { key: ->(result) { result.item_id.fetch(0) } })
      fake_squishling { |script| script.apprentice.reply(item_id: "item-1", note: "llm") }

      capture = with_apprentice { expect(matcher.call(line: "known line").item_id).to eq("item-1") }

      expect(sole(capture.reports)).to have_attributes(outcome: :apprentice_error, match: nil)
      expect(sole(capture.reports).error).to be_a(NoMethodError)
    end

    it "classifies a shadow run whose when: raised as apprentice_error" do
      matcher.squishling(apprentice_mode: { key: lambda(&:item_id), when: ->(**) { raise KeyError, "no flag" } })
      forbid_provider_calls!

      capture = with_apprentice { expect(matcher.call(line: "known line").item_id).to eq("item-1") }

      expect(sole(capture.reports)).to have_attributes(outcome: :apprentice_error, match: nil, error: be_a(KeyError))
    end

    it "classifies a shadow run whose compare: raised as apprentice_error, though its answers were classified" do
      matcher.squishling(apprentice_mode: { key: lambda(&:item_id), compare: ->(*, **) { raise ArgumentError } })

      report = shadow("known line", { item_id: "item-1", note: "llm" })

      expect(report).to have_attributes(outcome: :apprentice_error, match: nil, error: be_a(ArgumentError))
    end

    it "lets compare: decide the match, and key: only the outcome" do
      matcher.squishling(apprentice_mode: { key: lambda(&:item_id), compare: ->(*, **) { true } })

      report = shadow("known line", { item_id: "item-2", note: "llm" })

      expect(report).to have_attributes(outcome: :different, match: true)
    end

    it "gives the report hook outcome:, and nil without a key:" do
      seen = []
      hook = ->(outcome:, match:) { seen << [outcome, match] }
      matcher.squishling(apprentice_mode: { key: lambda(&:item_id), report: hook })
      fake_squishling { |script| script.apprentice.reply(item_id: "item-2", note: "llm") }

      matcher.call(line: "known line")
      matcher.squishling(apprentice_mode: { report: hook })
      matcher.call(line: "known line")

      expect(seen).to eq([[:different, false], [nil, false]])
    end

    it "treats nil, blank Strings, and empty collections as no answer" do
      expect([nil, "", " \n", [], {}].map { |answer| Squishling::Apprentice.empty_answer?(answer) }).to all(be(true))
      expect([0, false, "x", [nil]].map { |answer| Squishling::Apprentice.empty_answer?(answer) }).to all(be(false))
      expect(Squishling::Apprentice.outcome({ "id" => 1 }, { id: 1 })).to eq(:same)
      expect(Squishling::Apprentice::OUTCOMES).to eq(
        %i[same both_empty baseline_only apprentice_only different apprentice_error]
      )
    end

    it "is checked by verify: key: takes the result alone" do
      broken = squishling_class do
        def self.to_s = "BadKey"
        squishling model: "test-model", purpose: "Match."
        squish :call, apprentice_mode: { key: ->(ruby, llm) { [ruby, llm] } } do
          string :item_id
        end
        squish :bare, apprentice_mode: { key: -> { :none } } do
          string :item_id
        end
        squish :named, apprentice_mode: { key: proc { |result, scope:| [result, scope] } } do
          string :item_id
        end
        squish :fine, apprentice_mode: { key: ->(result, *) { result.item_id } } do
          string :item_id
        end
        def call(line:) = { item_id: line }
        def bare(line:) = { item_id: line }
        def named(line:) = { item_id: line }
        def fine(line:) = { item_id: line }
      end

      messages = Squishling.verify(broken).problems.map { |problem| "#{problem.label} #{problem.message}" }

      expect(messages).to contain_exactly(
        "BadKey#call apprentice_mode key: takes 2 positional arguments, but is called with the result alone",
        "BadKey#bare apprentice_mode key: doesn't take the result as a positional argument",
        "BadKey#named apprentice_mode key: requires scope:, but is called with the result alone"
      )
    end

    it "must be a Proc" do
      expect { matcher.squishling(apprentice_mode: { key: :item_id }) }
        .to raise_error(Squishling::ConfigurationError, /apprentice_mode key: must be a Proc/)
    end
  end

  describe "the request that produced the result" do
    it "is the accepted attempt's, after a retry" do
      klass.squishling(escalation: [{ model: "test-model", attempts: 2 }])
      stub_llm({ "priority" => 1 }, high)

      klass.call(text: "site down")

      metadata = sole(reports)[:metadata]
      expect(metadata[:request_id]).to eq("#{metadata[:call_id]}.2")
    end

    it "is the picked sample's, on a judged squishsum" do
      klass.squishling(harness: :judged_squishsum, escalation: %w[model-a model-b])
      stub_llm_chats([low], [high], [{ "verdict" => "b", "reason" => "outage" }])
      observed = []
      Squishling.configure do |c|
        c.outer_loop_agent = Object.new.tap do |o|
          o.define_singleton_method(:around) { |call, &block| block.call.tap { observed << call } }
        end
      end

      klass.call(text: "site down")

      sample_b = observed.find { |call| call.sample == "b" }
      expect(sole(reports)[:metadata][:request_id]).to eq(sample_b.request_id)
      expect(observed.map(&:request_id).uniq.size).to eq(3)
      expect(observed.map(&:apprentice).uniq).to eq([true])
    end
  end

  describe "verifying" do
    it "accepts a compare: lambda that takes the inputs as a third positional Hash" do
      positional = squishling_class do
        squishling model: "test-model", purpose: "Classify.",
          apprentice_mode: { compare: ->(ruby, llm, inputs) { ruby == llm && inputs.key?(:text) } }
        output_schema { string :priority }
        def call(text:) = { priority: text }
      end

      expect(Squishling.verify(positional).problems).to be_empty
    end

    it "leaves a class's LLM-only methods alone" do
      mixed = squishling_class do
        squishling model: "test-model", purpose: "Classify.",
          apprentice_mode: { when: ->(text:) { text }, compare: ->(ruby, llm) { ruby == llm } }
        squish :summarize do
          string :summary
        end
        output_schema { string :priority }
        def call = { priority: "low" }
      end

      expect(Squishling.verify(mixed).problems.map(&:label)).not_to include(a_string_ending_with("#summarize"))
    end

    it "flags a compare: that needs more positional arguments than it is called with" do
      greedy = squishling_class do
        def self.to_s = "Greedy"
        squishling model: "test-model", purpose: "Classify."
        squish :call, apprentice_mode: { compare: ->(ruby, llm, inputs, extra) { [ruby, llm, inputs, extra] } } do
          string :priority
        end
        squish :named, apprentice_mode: { compare: ->(ruby, llm, extra, **) { [ruby, llm, extra] } } do
          string :priority
        end
        def call(text:) = { priority: text }
        def named(text:) = { priority: text }
      end

      messages = Squishling.verify(greedy).problems.map { |problem| "#{problem.label} #{problem.message}" }

      expect(messages).to include(
        "Greedy#call apprentice_mode compare: takes 4 positional arguments, but is called with two results and " \
        "the inputs",
        "Greedy#named apprentice_mode compare: takes 3 positional arguments, but is called with two results"
      )
    end

    it "flags a method without an implementation, and when: or compare: that can't take the inputs" do
      broken = squishling_class do
        def self.to_s = "Broken"
        squishling model: "test-model", purpose: "Classify."
        squish :call, apprentice_mode: { when: ->(missing:) { missing }, compare: ->(a, b) { a == b } } do
          string :priority
        end
        squish :ghost, apprentice_mode: true do
          string :priority
        end
        squish :other, apprentice_mode: { compare: ->(**) { true } } do
          string :priority
        end
        def call(text:) = { priority: text }
        def other(text:) = { priority: text }
      end

      messages = Squishling.verify(broken).problems.map { |problem| "#{problem.label} #{problem.message}" }

      expect(messages).to include(
        "Broken#call apprentice_mode when: requires missing:, which is not an input of the method",
        "Broken#call apprentice_mode compare: doesn't take the method's inputs as keywords (add **)",
        "Broken#other apprentice_mode compare: doesn't take the two results (the Ruby result and the LLM's) as " \
        "positional arguments",
        "Broken#ghost apprentice_mode: has no Ruby implementation to run alongside the LLM"
      )
    end
  end
end
