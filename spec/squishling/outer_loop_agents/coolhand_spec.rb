# frozen_string_literal: true

RSpec.describe Squishling::OuterLoopAgents::Coolhand do
  # The one item of a list that should hold exactly one.
  def sole(list)
    expect(list.size).to eq(1)
    list.first
  end

  # Runs the block, then waits for the feedback worker to send what it was given (into a `feedback` Queue), so what was
  # (not) sent can be asserted. A worker that didn't finish in time is a timeout here, not a mismatch of what was sent.
  def settled
    yield
    expect(described_class.drain(timeout: 5)).to be(true)
    Array.new(feedback.size) { feedback.pop }
  end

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
  let(:declared) { [] }
  let(:settings) { Struct.new(:api_key, :enabled).new("key", true) }

  # Stand-in for the coolhand gem: records each declaration and the thread it was made on.
  let(:coolhand) do
    log = declared
    config = settings
    Module.new do
      define_singleton_method(:with_context) do |**context, &block|
        log << [context, Thread.current]
        block.call
      end
      define_singleton_method(:configuration) { config }
    end
  end

  let(:feedback) { [] }
  let(:flushed) { [] }

  # The coolhand gem with client ids: with_context takes client_unique_id:, and feedback is recorded (in feedback).
  let(:coolhand_with_ids) do
    log = declared
    sent = feedback
    config = settings
    service = Object.new.tap { |object| object.define_singleton_method(:create_feedback) { |hash| sent << hash } }
    flushes = flushed
    Module.new do
      define_singleton_method(:flush) do |**|
        flushes << :called
        true
      end
      define_singleton_method(:with_context) do |reporter: nil, workload: nil, template: nil, client_unique_id: nil,
                                                 &block|
        log << [{ reporter:, workload:, template:, client_unique_id: }.compact, Thread.current]
        block.call
      end
      define_singleton_method(:configuration) { config }
      define_singleton_method(:feedback_service) { service }
    end
  end

  def contexts
    declared.map(&:first)
  end

  describe "when Coolhand is configured and no outer-loop agent is declared" do
    before { stub_const("Coolhand", coolhand) }

    it "declares the workload and the escalation level of each attempt" do
      stub_llm(bad, high)

      klass.call(text: "x")

      expect(contexts).to eq([
        { reporter: "squishling",
          workload: { key: "TicketTriage#call", name: "TicketTriage#call", description: "TicketTriage#call" },
          template: { key: "TicketTriage#call/squish:L1", name: "TicketTriage#call · squish L1" } },
        { reporter: "squishling",
          workload: { key: "TicketTriage#call", name: "TicketTriage#call", description: "TicketTriage#call" },
          template: { key: "TicketTriage#call/squish:L2", name: "TicketTriage#call · squish L2" } }
      ])
    end

    it "describes the workload as the method, not the purpose, however the purpose is computed" do
      klass.purpose { "Triage ticket #{rand(1_000_000)}." }
      stub_llm(high)

      klass.call(text: "x")

      expect(contexts.map { |context| context.dig(:workload, :description) }).to eq(["TicketTriage#call"])
    end

    it "marks the description (rescue) when squish! handed the call to the LLM, keeping one workload key" do
      klass.define_method(:call) do |text:|
        raise ArgumentError, "unparseable: #{text}"
      rescue ArgumentError
        squish!
      end
      stub_llm(high)

      expect(klass.call(text: "x").priority).to eq("high")
      expect(contexts.map { |context| context[:workload] }).to eq([
        { key: "TicketTriage#call", name: "TicketTriage#call", description: "TicketTriage#call (rescue)" }
      ])
    end

    it "yields once and returns the block's value from Coolhand.with_context" do
      call = Squishling::OuterLoopAgent::Call.new(label: "A#b", purpose: "p", harness: :escalation, handed_off: false,
        role: nil, sample: nil, attempt: 1, attempts: 1, model: "m", provider: nil, request: :chat)

      expect(described_class.new.around(call) { :response }).to eq(:response)
    end

    it "keeps the model out of the template key" do
      stub_llm(high)

      klass.call(text: "x")

      expect(contexts.first[:template].keys).to eq(%i[key name])
      expect(contexts.first[:template].values.join).not_to match(/haiku|sonnet/)
    end

    it "names the samples a and b, declared on the worker threads that make the requests" do
      klass.squishling(harness: :squishsum)
      asked = Queue.new
      stub_llm_chats([high], [high], on_ask: ->(_) { asked << Thread.current })

      klass.call(text: "x")

      expect(contexts.map { |context| context[:template] }).to contain_exactly(
        { key: "TicketTriage#call/sample:a", name: "TicketTriage#call · sample a" },
        { key: "TicketTriage#call/sample:b", name: "TicketTriage#call · sample b" }
      )
      threads = declared.map(&:last)
      expect(threads).not_to include(Thread.current)
      expect(threads).to match_array(Array.new(asked.size) { asked.pop })
    end

    it "names the judge, for a chat model and a System One model" do
      klass.squishling(harness: :judged_squishsum)
      stub_llm_chats([high], [low], [{ "verdict" => "a", "reason" => "outage" }])
      klass.call(text: "x")
      expect(contexts.last[:template]).to eq(key: "TicketTriage#call/judge", name: "TicketTriage#call · judge")

      declared.clear
      klass.squishling(harness: { type: :judged_squishsum, judge: { model: "jev-latest", type: :judgment } })
      stub_llm_chats([high], [low])
      stub_judgment({ choice: :a, probabilities: { a: 0.9, b: 0.05, neither: 0.05 } })
      klass.call(text: "x")
      expect(contexts.last[:template]).to eq(key: "TicketTriage#call/judge", name: "TicketTriage#call · judge")
    end

    it "doesn't declare when outer-loop agent is false" do
      Squishling.configure { |c| c.outer_loop_agent = false }
      stub_llm(high)

      klass.call(text: "x")

      expect(declared).to be_empty
    end

    it "doesn't break the call over a key Coolhand would reject" do
      ["A" * 300, " Padded", "Doubled//Slash", "/Leading", "Bell\a", "Zero\u200BWidth", "\u00A0NoBreakSpace",
       "Bidi\u202E", "Invalid\xFF", "\xDCber".dup.force_encoding("ISO-8859-1")].each do |name|
        rejected = Class.new(klass).tap { |subclass| subclass.define_singleton_method(:to_s) { name } }
        stub_llm(high)

        expect(rejected.call(text: "x").priority).to eq("high")
      end
      expect(declared).to be_empty
    end

    it "leaves a method undeclared whose name ends in a space or slash Coolhand would reject" do
      ["call\u00A0", "/"].map(&:to_sym).each do |name|
        klass.define_method(name) { |text:| squish!(context: { text: }) }
        klass.squish name
        stub_llm(high)

        expect(klass.new.public_send(name, text: "x").priority).to eq("high")
      end
      expect(declared).to be_empty
    end

    it "still declares a label with inner spaces or letters outside ASCII" do
      ["Ticket Triage", "Überprüfung", "チケット"].each do |name|
        named = Class.new(klass).tap { |subclass| subclass.define_singleton_method(:to_s) { name } }
        stub_llm(high)

        named.call(text: "x")
      end

      expect(contexts.map { |context| context.dig(:workload, :key) })
        .to eq(["Ticket Triage#call", "Überprüfung#call", "チケット#call"])
    end
  end

  describe "when Coolhand isn't ready" do
    it "doesn't declare without an api key" do
      stub_const("Coolhand", coolhand)
      settings.api_key = " "
      stub_llm(high)

      klass.call(text: "x")

      expect(declared).to be_empty
    end

    it "doesn't declare when Coolhand is disabled" do
      stub_const("Coolhand", coolhand)
      settings.enabled = false
      stub_llm(high)

      klass.call(text: "x")

      expect(declared).to be_empty
    end

    it "doesn't declare, or break the call, when Coolhand can't report its configuration" do
      stub_const("Coolhand", Module.new do
        def self.with_context(**) = yield
        def self.configuration = Object.new
      end)
      stub_llm(high)

      expect(klass.call(text: "x").priority).to eq("high")
    end

    it "doesn't declare with a Coolhand that can't declare workloads" do
      stub_const("Coolhand", Module.new { def self.configuration = Struct.new(:api_key, :enabled).new("k", true) })
      stub_llm(high)

      expect(klass.call(text: "x").priority).to eq("high")
    end
  end

  describe "outer_loop_agent = :coolhand" do
    it "declares even without an api key" do
      stub_const("Coolhand", coolhand)
      settings.api_key = nil
      Squishling.configure { |c| c.outer_loop_agent = :coolhand }
      stub_llm(high)

      klass.call(text: "x")

      expect(contexts.size).to eq(1)
    end

    it "raises a clear ConfigurationError at setup when the gem is missing" do
      hide_const("Coolhand")
      allow(described_class).to receive(:load_library).and_raise(LoadError)

      expect { Squishling.configure { |c| c.outer_loop_agent = :coolhand } }
        .to raise_error(Squishling::ConfigurationError, /needs the coolhand gem/)
    end

    it "loads the gem when only its version is defined (a gem installed from a path or git)" do
      stub_const("Coolhand", Module.new)
      loaded = coolhand
      allow(described_class).to receive(:load_library) { stub_const("Coolhand", loaded) }

      expect { Squishling.configure { |c| c.outer_loop_agent = :coolhand } }.not_to raise_error
      expect(described_class).to have_received(:load_library)
    end

    it "raises a clear ConfigurationError at setup when the gem can't declare workloads" do
      stub_const("Coolhand", Module.new)
      allow(described_class).to receive(:load_library) # the installed gem is too old: loading it adds nothing

      expect { Squishling.configure { |c| c.outer_loop_agent = :coolhand } }
        .to raise_error(Squishling::ConfigurationError, /Coolhand\.with_context/)
    end
  end

  describe "what the installed gem can tag" do
    it "reports no client ids and no experiment tags for a gem whose with_context can't be inspected" do
      stub_const("Coolhand", Module.new)

      expect(described_class.client_ids?).to be(false)
      expect(described_class.experiment_tags?).to be(false)
    end

    it "reports the keywords its with_context takes" do
      stub_const("Coolhand", Module.new do
        def self.with_context(client_unique_id: nil, experiment_key: nil, **, &) = [client_unique_id, experiment_key]
      end)

      expect(described_class.client_ids?).to be(true)
      expect(described_class.experiment_tags?).to be(false) # no arm: or fingerprint: of its own, only **
    end
  end

  describe "apprentice mode" do
    before do
      klass.class_eval { def call(text:) = { priority: text.include?("down") ? "high" : "low", team: "api" } }
      klass.squishling(apprentice_mode: true)
    end

    it "tags each request with its id, marks the workload, and sends the hardened result as feedback on a mismatch" do
      stub_const("Coolhand", coolhand_with_ids)
      stub_llm(low)

      expect(klass.call(text: "site down").priority).to eq("high")

      context = sole(contexts)
      expect(context[:client_unique_id]).to match(/\A\h{8}-\h{4}-\h{4}-\h{4}-\h{12}\.1\z/)
      expect(context.dig(:workload, :description)).to eq("TicketTriage#call (apprentice)")
      expect(context.dig(:workload, :key)).to eq("TicketTriage#call")
      expect(feedback).to eq([{
        client_unique_id: context[:client_unique_id], sentiment: "dislike",
        explanation: "TicketTriage#call's Ruby implementation returned the revised output (Squishling apprentice)",
        creator_unique_id: "squishling", creator_type: "agent", revised_output: '{"priority":"high","team":"api"}'
      }])
    end

    it "leaves a mismatch's revised output out when it is over 64KB, and says so, rather than cut it" do
      klass.class_eval { def call(**) = { priority: "high", team: "x" * (64 * 1024) } }
      stub_const("Coolhand", coolhand_with_ids)
      stub_llm(low)

      klass.call(text: "site down")

      expect(sole(feedback)).to include(sentiment: "dislike")
      expect(sole(feedback)).not_to have_key(:revised_output)
      expect(sole(feedback)[:explanation]).to eq(
        "TicketTriage#call's Ruby implementation returned the revised output, too large to include " \
        "(Squishling apprentice)"
      )
    end

    it "sends a revised output that is exactly 64KB" do
      stub_const("Coolhand", coolhand_with_ids)
      stub_llm(low)
      max = Squishling::OuterLoopAgent::MAX_REPORTED_OUTPUT_BYTES
      size = max - '{"priority":"high","team":""}'.bytesize
      klass.class_eval { define_method(:call) { |**| { priority: "high", team: "x" * size } } }

      klass.call(text: "site down")

      expect(sole(feedback)[:revised_output].bytesize).to eq(max)
    end

    it "keeps feedback linked when the workload, or just its template, can't be declared" do
      stub_const("Coolhand", coolhand_with_ids)
      ["A" * 300, "A" * 245, "Doubled//Slash"].each do |name|
        subclass = Class.new(klass).tap { |named| named.define_singleton_method(:to_s) { name } }
        stub_llm(low)

        expect(subclass.call(text: "site down").priority).to eq("high")
      end

      expect(feedback.size).to eq(3)
      expect(contexts).to eq(feedback.map { |entry| entry.slice(:client_unique_id) })
    end

    it "tags the request with the caller's own call id, and sends the feedback against it" do
      stub_const("Coolhand", coolhand_with_ids)
      stub_llm(low)

      Squishling.with_call_id("ticket-123") { klass.call(text: "site down") }

      expect(sole(contexts)[:client_unique_id]).to eq("ticket-123.1")
      expect(sole(feedback)).to include(client_unique_id: "ticket-123.1", sentiment: "dislike")
    end

    it "sends the feedback right away, without waiting on Coolhand's log queue" do
      stub_const("Coolhand", coolhand_with_ids)
      stub_llm(high)

      klass.call(text: "site down")

      expect(flushed).to be_empty
      expect(feedback.size).to eq(1)
    end

    it "likes a match, without a revised output" do
      stub_const("Coolhand", coolhand_with_ids)
      stub_llm(high)

      klass.call(text: "site down")

      expect(sole(feedback)).to include(sentiment: "like", client_unique_id: sole(contexts)[:client_unique_id])
      expect(sole(feedback)).not_to have_key(:revised_output)
    end

    it "sends nothing when the shadow run failed" do
      stub_const("Coolhand", coolhand_with_ids)
      stub_llm(Squishling::LLMError.new("rate limited"))

      klass.call(text: "site down")

      expect(feedback).to be_empty
    end

    it "sends no client id and no feedback with a gem that can't tag logs with one" do
      sent = feedback
      service = Object.new.tap { |object| object.define_singleton_method(:create_feedback) { |hash| sent << hash } }
      coolhand.define_singleton_method(:feedback_service) { service }
      stub_const("Coolhand", coolhand)
      stub_llm(low)

      klass.call(text: "site down")

      expect(sole(contexts)).not_to have_key(:client_unique_id)
      expect(feedback).to be_empty
    end
  end

  describe "what a person did with an apprentice call" do
    let(:feedback) { Queue.new }
    let(:log) { StringIO.new }

    before do
      stub_const("Coolhand", coolhand_with_ids)
      Squishling.configure { |c| c.logger = Logger.new(log) }
    end

    it "sends the chosen answer as feedback from a person, with the apprentice's result as the original output" do
      sent = settled do
        Squishling.record_outcome(request_id: "ticket-123.2", chosen: { priority: "high", team: nil },
          apprentice: low, person: "user-7")
      end

      expect(sent).to eq([{
        client_unique_id: "ticket-123.2", creator_type: "human", creator_unique_id: "user-7",
        explanation: "A person chose this answer (Squishling apprentice outcome)",
        revised_output: '{"priority":"high","team":null}', original_output: '{"priority":"low","team":"api"}'
      }])
    end

    it "sends chosen: even where the hardened result is kept in the process, since the app passed it on purpose" do
      Squishling.configure { |c| c.apprentice_report_baseline_output = false }

      sent = settled { Squishling.record_outcome(call_id: "ticket-123", chosen: { priority: "low", team: nil }) }

      expect(sole(sent)).to include(revised_output: '{"priority":"low","team":null}')
    end

    it "sends nothing for an answer that is refused" do
      sent = settled do
        expect { Squishling.record_outcome(call_id: "t", chosen: Object.new) }
          .to raise_error(Squishling::ConfigurationError, /Object can't be sent as JSON/)
        expect { Squishling.record_outcome(call_id: "t", chosen: { team: "x" * (64 * 1024) }) }
          .to raise_error(Squishling::ConfigurationError, /chosen: is over 65536 bytes/)
      end

      expect(sent).to be_empty
    end

    it "names only the call when given a call id, so the server can resolve it to the accepted request" do
      sent = settled { Squishling.record_outcome(call_id: "ticket-123", chosen: { priority: "low", team: nil }) }

      expect(sole(sent)).to include(client_unique_id: "ticket-123", creator_type: "human",
        revised_output: '{"priority":"low","team":null}')
    end

    it "sends no sentiment, and leaves out the original output and the person when they weren't given" do
      sent = settled { Squishling.record_outcome(request_id: "ticket-123.1", chosen: { priority: "low", team: "api" }) }

      expect(sole(sent).keys).to contain_exactly(:client_unique_id, :explanation, :revised_output, :creator_type)
    end

    it "sends nothing with a gem that can't tag logs with a client id" do
      stub_const("Coolhand", coolhand)

      expect(settled { Squishling.record_outcome(request_id: "ticket-123.1", chosen: { priority: "low" }) }).to be_empty
    end

    it "raises what Coolhand can't do on the caller's thread with raise_errors: true, as other feedback does" do
      agent = described_class.new(raise_errors: true)
      allow(agent).to receive(:send_in_background).and_raise(RuntimeError, "no thread")

      expect do
        agent.outcome(Squishling::OuterLoopAgent::Outcome.new(request_id: "a.1", call_id: nil, chosen: {},
          apprentice: nil, person: nil))
      end.to raise_error(RuntimeError, "no thread")
    end

    it "logs a failure by class and never raises it" do
      failing = Object.new.tap { |service| service.define_singleton_method(:create_feedback) { |_| raise "boom" } }
      coolhand_with_ids.define_singleton_method(:feedback_service) { failing }

      expect { settled { Squishling.record_outcome(request_id: "ticket-123.1", chosen: { priority: "low" }) } }
        .not_to raise_error
      expect(log.string).to include("Coolhand feedback was not sent (RuntimeError)")
      expect(log.string).not_to include("boom")
    end
  end

  describe "rejected output" do
    let(:feedback) { Queue.new }
    let(:good) { { "priority" => "high" } }
    let(:wrong) { { "priority" => 1 } }
    let(:log) { StringIO.new }

    def feedback_service(&create)
      Object.new.tap { |service| service.define_singleton_method(:create_feedback, &create) }
    end

    before do
      stub_const("Coolhand", coolhand_with_ids)
      Squishling.configure { |c| c.logger = Logger.new(log) }
      klass.output_schema { string :priority, validate: ->(value, **) { "must not be #{value}" if value == "low" } }
      klass.squish_validate { |result| ["team #{result.priority} is unknown", "try again"] if result.priority == "mid" }
    end

    it "dislikes the rejected request once per message, with the message as the explanation" do
      stub_llm({ "priority" => "low" }, { "priority" => "mid" }, good)
      klass.squishling(escalation: [{ model: "test-model", attempts: 3 }])

      sent = settled { klass.call(text: "x") }

      ids = contexts.map { |context| context[:client_unique_id] }
      by_request = sent.group_by { |hash| hash[:client_unique_id] }
      expect(by_request.keys).to contain_exactly(ids[0], ids[1])
      expect(by_request[ids[0]]).to eq([{
        client_unique_id: ids[0], sentiment: "dislike", creator_unique_id: "squishling", creator_type: "agent",
        explanation: "TicketTriage#call output rejected (validator): priority: must not be low"
      }])
      expect(by_request[ids[1]].map { |hash| hash[:explanation] }).to eq([
        "TicketTriage#call output rejected (validator): team mid is unknown",
        "TicketTriage#call output rejected (validator): try again"
      ])
    end

    it "reports schema and parse failures too, and skips the cap's notice" do
      klass.squishling(escalation: [{ model: "test-model", attempts: 3 }])
      stub_llm(wrong, "not json", good)

      sent = settled { klass.call(text: "x") }

      expect(sent.map { |hash| hash[:explanation][/\((\w+)\)/, 1] }).to contain_exactly("schema", "parse")
    end

    it "says which kind of request a rejected reply answered" do
      klass.squishling(harness: :squishsum, escalation: [{ model: "test-model", attempts: 2 }])
      stub_llm_chats([wrong, good], [good])

      sent = settled { klass.call(text: "x") }

      expect(sent.map { |hash| hash[:explanation] }).to eq(["TicketTriage#call sample a output rejected (schema): " \
                                                            "value at `/priority` is not a string"])
    end

    it "tags the rejected request it names when the workload can't be declared" do
      subclass = Class.new(klass).tap { |named| named.define_singleton_method(:to_s) { "Doubled//Slash" } }
      subclass.squishling(escalation: [{ model: "test-model", attempts: 2 }])
      stub_llm(wrong, good)

      sent = settled { subclass.call(text: "x") }

      expect(contexts.map(&:keys)).to eq([[:client_unique_id]] * 2)
      expect(sole(sent)[:client_unique_id]).to eq(contexts.first[:client_unique_id])
    end

    it "cuts a long explanation" do
      klass.squish_validate { |_| "x" * 5_000 }
      stub_llm(good, good)
      klass.squishling(escalation: [{ model: "test-model", attempts: 2 }])

      sent = settled { expect { klass.call(text: "x") }.to raise_error(Squishling::InvalidOutputError) }

      expect(sent.map { |hash| hash[:explanation].length }).to eq([1_000, 1_000])
    end

    it "sends nothing when coolhand_rejection_feedback is false" do
      Squishling.configure { |c| c.coolhand_rejection_feedback = false }
      stub_llm(wrong, good)
      expect(described_class).not_to receive(:feedback_runner)

      klass.call(text: "x")
    end

    it "sends nothing with a gem that can't tag logs with client ids" do
      sent = feedback
      coolhand.define_singleton_method(:feedback_service) { feedback_service { |hash| sent << hash } }
      stub_const("Coolhand", coolhand)
      stub_llm(wrong, good)
      expect(described_class).not_to receive(:feedback_runner)

      klass.call(text: "x")
    end

    it "sends nothing for a rejection without a request id" do
      rejection = Squishling::OuterLoopAgent::Rejection.new(label: "TicketTriage#call", call_id: nil, request_id: nil,
        role: nil, sample: nil, attempt: 1, attempts: 1, model: nil, apprentice: false,
        errors: [Squishling::InvalidOutputError::Detail.new("bad", :schema)])
      expect(described_class).not_to receive(:feedback_runner)

      described_class.new.invalid_output(rejection)
    end

    it "doesn't make the call wait for Coolhand" do
      gate = Queue.new
      service = feedback_service { |_hash| gate.pop }
      coolhand_with_ids.define_singleton_method(:feedback_service) { service }
      stub_llm(wrong, good)

      begin
        expect(klass.call(text: "x").priority).to eq("high")

        expect(described_class.feedback_runner.pending).to eq(1)
      ensure
        gate << :go # whatever failed above, the worker must not stay blocked on it
      end
      expect(described_class.drain(timeout: 5)).to be(true)
    end

    it "starts a fresh feedback worker after a reset, leaving the stuck one's jobs behind" do
      stuck = described_class.feedback_runner
      gate = Queue.new
      stuck.call(-> { gate.pop })

      begin
        described_class.reset_feedback_runner!

        fresh = described_class.feedback_runner
        ran = Queue.new
        expect(fresh).not_to equal(stuck)
        expect(fresh.call(-> { ran << :ok })).to be(true)
        expect(ran.pop).to eq(:ok) # runs while the stuck worker is still blocked
        expect(described_class.feedback_runner).to equal(fresh)
      ensure
        gate << :go # the stuck worker must not stay blocked on it
      end
      expect(stuck.drain(timeout: 5)).to be(true)
    end

    it "queues a bounded number of rejections and drops the rest, logged, instead of starting a thread for each" do
      runner = Squishling::Apprentice::ThreadRunner.new(size: 1, max_queue: 2, name: "Coolhand feedback")
      allow(described_class).to receive(:feedback_runner).and_return(runner)
      gate = Queue.new
      service = feedback_service { |_hash| gate.pop }
      coolhand_with_ids.define_singleton_method(:feedback_service) { service }
      rejection = Squishling::OuterLoopAgent::Rejection.new(label: "TicketTriage#call", call_id: "c", request_id: "c.1",
        role: nil, sample: nil, attempt: 1, attempts: 1, model: nil, apprentice: false,
        errors: [Squishling::InvalidOutputError::Detail.new("bad", :validator)])

      5.times { described_class.new.invalid_output(rejection) }

      expect(runner.pending).to eq(2)
      expect(log.string.scan("Coolhand feedback run dropped: 2 runs already pending").size).to eq(3)
      2.times { gate << :go }
      expect(runner.drain(timeout: 5)).to be(true)
    end

    it "logs a feedback that couldn't be sent, and never raises it into the call" do
      coolhand_with_ids.define_singleton_method(:feedback_service) { raise "no client" }
      stub_llm(wrong, good)

      settled { expect(klass.call(text: "x").priority).to eq("high") }

      expect(log.string).to include("Coolhand feedback was not sent (RuntimeError)")
      expect(log.string).not_to include("no client")
    end

    it "logs, and doesn't raise into the call, when no thread can be started" do
      allow(described_class).to receive(:feedback_runner).and_return(Squishling::Apprentice::ThreadRunner.new)
      allow(Thread).to receive(:new).and_raise(ThreadError, "can't create Thread")
      stub_llm(wrong, good)

      expect(klass.call(text: "x").priority).to eq("high")

      expect(log.string).to include("Coolhand feedback was not sent (ThreadError)")
    end

    it "rejects a non-boolean setting" do
      expect { Squishling.configure { |c| c.coolhand_rejection_feedback = nil } }
        .to raise_error(Squishling::ConfigurationError, /coolhand_rejection_feedback/)
    end
  end
end
