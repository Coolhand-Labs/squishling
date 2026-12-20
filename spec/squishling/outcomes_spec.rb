# frozen_string_literal: true

require "squishling/testing"

RSpec.describe Squishling::Outcomes do
  include Squishling::Testing::RSpec

  # An outer-loop agent that takes outcomes (and, like any, wraps a request).
  let(:agent_class) do
    Class.new do
      attr_reader :outcomes

      def initialize = @outcomes = []
      def around(_call) = yield

      def outcome(outcome) = @outcomes << outcome
    end
  end
  let(:agent) { agent_class.new }

  let(:klass) do
    Class.new do
      include Squishling

      squishling escalation: [{ model: "test-model", attempts: 2 }], apprentice_mode: true
      purpose "Triage the ticket."
      output_schema do
        string :priority
        optional(:team) { string }
      end

      def self.to_s = "Triage"

      def call(text:) = squishling_result(priority: text.include?("down") ? "high" : "low", team: nil)
    end
  end

  def sole(list)
    expect(list.size).to eq(1)
    list.first
  end

  describe "arguments" do
    before { Squishling.configure { |config| config.outer_loop_agent = agent } }

    it "tells an outer-loop agent that takes outcomes, with the answers as plain JSON data" do
      llm = klass.call(text: "ok")

      expect(Squishling.record_outcome(request_id: "ticket-1.2", chosen: { priority: "high", team: nil },
        apprentice: llm, person: 7)).to be_nil

      expect(sole(agent.outcomes)).to eq(Squishling::OuterLoopAgent::Outcome.new(
        request_id: "ticket-1.2", call_id: nil, chosen: { "priority" => "high", "team" => nil },
        apprentice: { "priority" => "low", "team" => nil }, person: "7"
      ))
    end

    it "sends a typed result and the same Hash as the same data" do
      typed = klass.call(text: "down")

      Squishling.record_outcome(request_id: "a.1", chosen: typed)
      Squishling.record_outcome(request_id: "a.1", chosen: typed.to_h)

      expect(agent.outcomes.map(&:chosen).uniq).to eq([{ "priority" => "high", "team" => nil }])
    end

    it "leaves the apprentice's result and the person out when they weren't given" do
      Squishling.record_outcome(request_id: "a.1", chosen: { priority: "low" })

      expect(sole(agent.outcomes)).to have_attributes(apprentice: nil, person: nil)
    end

    ["", "a\xFF.1", " a.1", "a.1\n", "a​.1", "a" * 256, 5, :sym].each do |bad|
      it "refuses the request id #{bad.inspect[0, 20]}" do
        expect { Squishling.record_outcome(request_id: bad, chosen: { priority: "low" }) }
          .to raise_error(Squishling::ConfigurationError, /record_outcome request_id: needs a String of 1-255/)
        expect(agent.outcomes).to be_empty
      end
    end

    it "reports against the call as a whole when given its call id, with no request id" do
      Squishling.record_outcome(call_id: "ticket-123", chosen: { priority: "low" })

      expect(sole(agent.outcomes)).to have_attributes(call_id: "ticket-123", request_id: nil,
        chosen: { "priority" => "low" })
    end

    it "takes a call id that ties a with_call_id block to its outcome" do
      Squishling.with_call_id("ticket-9") { klass.call(text: "ok") }

      Squishling.record_outcome(call_id: "ticket-9", chosen: { priority: "low" })

      expect(sole(agent.outcomes).call_id).to eq("ticket-9")
    end

    ["", " a", "a\n", "a\u200Bb", "a" * 251, 5, :sym].each do |bad|
      it "refuses the call id #{bad.inspect[0, 20]}" do
        expect { Squishling.record_outcome(call_id: bad, chosen: { priority: "low" }) }
          .to raise_error(Squishling::ConfigurationError, /record_outcome call_id: needs a String of 1-250/)
        expect(agent.outcomes).to be_empty
      end
    end

    it "needs exactly one of the request id and the call id" do
      [{}, { request_id: "a.1", call_id: "a" }].each do |ids|
        expect { Squishling.record_outcome(chosen: { priority: "low" }, **ids) }
          .to raise_error(Squishling::ConfigurationError, /exactly one of request_id: .* or call_id:/)
      end
      expect(agent.outcomes).to be_empty
    end

    it "takes a request id in another encoding, as UTF-8" do
      Squishling.record_outcome(request_id: "a.1".encode(Encoding::UTF_16LE), chosen: { priority: "low" })

      expect(sole(agent.outcomes).request_id.encoding).to eq(Encoding::UTF_8)
    end

    it "takes a request id up to Coolhand's limit" do
      Squishling.record_outcome(request_id: "a" * 255, chosen: { priority: "low" })

      expect(agent.outcomes.size).to eq(1)
    end

    it "refuses a nil chosen, which would read as no answer instead of 'none of them'" do
      expect { Squishling.record_outcome(request_id: "a.1", chosen: nil) }
        .to raise_error(Squishling::ConfigurationError, /not nil/)
    end

    it "treats a blank person as none" do
      Squishling.record_outcome(request_id: "a.1", chosen: { priority: "low" }, person: "  ")

      expect(sole(agent.outcomes).person).to be_nil
    end

    it "checks for a blank person after converting to UTF-8" do
      Squishling.record_outcome(request_id: "a.1", chosen: { priority: "low" }, person: "  ".encode(Encoding::UTF_16))

      expect(sole(agent.outcomes).person).to be_nil
    end

    [Encoding::UTF_8, Encoding::BINARY, Encoding::UTF_16LE].each do |encoding|
      it "keeps a person's 250 characters from #{encoding} and freezes only the UTF-8 copy" do
        id = " #{'é' * 248} "
        person = encoding == Encoding::BINARY ? id.b : id.encode(encoding)
        original = person.dup

        Squishling.record_outcome(request_id: "a.1", chosen: { priority: "low" }, person:)

        expect(person).not_to be_frozen
        expect(person.encoding).to eq(original.encoding)
        expect(person).to eq(original)
        reported = sole(agent.outcomes).person
        expect(reported).to eq(id)
        expect(reported.encoding).to eq(Encoding::UTF_8)
        expect(reported).to be_frozen
      end

      it "reports a copy of a #{encoding} person that the caller can't change afterwards" do
        id = "person-é"
        person = encoding == Encoding::BINARY ? id.b : id.encode(encoding)

        Squishling.record_outcome(request_id: "a.1", chosen: { priority: "low" }, person:)
        reported = sole(agent.outcomes).person
        person.clear

        expect(reported).not_to equal(person)
        expect(reported).to eq(id)
        expect(reported).to be_frozen
      end
    end

    it "refuses an answer JSON can't hold, naming the argument and not the value" do
      expect { Squishling.record_outcome(request_id: "a.1", chosen: { priority: Float::NAN }) }
        .to raise_error(Squishling::ConfigurationError, /chosen: can't be written as JSON/)
      expect { Squishling.record_outcome(request_id: "a.1", chosen: { priority: "x" }, apprentice: { p: "\xFF" }) }
        .to raise_error(Squishling::ConfigurationError, /apprentice: can't be written as JSON/)
    end

    describe "what chosen: and apprentice: may hold" do
      let(:model) do
        Class.new do
          def self.to_s = "Ticket"

          def initialize = @secret = "the ssn"
          def as_json(*) = { "secret" => @secret }
          def to_json(*) = as_json.to_json
        end
      end

      it "refuses an object that isn't plain data, naming its class and never its attributes" do
        refusal = /record_outcome (chosen|apprentice):.*Ticket can't be sent as JSON/
        [{ chosen: { priority: model.new } }, { chosen: { priority: "x" }, apprentice: model.new }].each do |args|
          expect { Squishling.record_outcome(request_id: "a.1", **args) }
            .to raise_error(Squishling::ConfigurationError, refusal) { |error|
              expect(error.message).not_to include("the ssn")
            }
        end
        expect(agent.outcomes).to be_empty
      end

      it "refuses a plain Object instead of sending its inspect text" do
        expect { Squishling.record_outcome(request_id: "a.1", chosen: Object.new) }
          .to raise_error(Squishling::ConfigurationError, /Object can't be sent as JSON/)
      end

      it "sends what to_squishling returns, as any input does" do
        model.define_method(:to_squishling) { { priority: "low", team: nil } }

        Squishling.record_outcome(request_id: "a.1", chosen: model.new, apprentice: { holder: model.new })

        expect(sole(agent.outcomes)).to have_attributes(chosen: { "priority" => "low", "team" => nil },
          apprentice: { "holder" => { "priority" => "low", "team" => nil } })
      end

      it "refuses a value that holds itself, and one nested too deeply, without a stack overflow" do
        cycle = []
        cycle << cycle
        deep = [1]
        2_000.times { deep = [deep] }

        [cycle, deep].each do |value|
          expect { Squishling.record_outcome(request_id: "a.1", chosen: value) }
            .to raise_error(Squishling::ConfigurationError, /chosen:/)
          expect { Squishling.record_outcome(request_id: "a.1", chosen: { priority: "x" }, apprentice: value) }
            .to raise_error(Squishling::ConfigurationError, /apprentice:/)
        end
      end

      it "refuses a file, which an outcome would send as a placeholder" do
        image = Squishling::Image.new(data: "\x89PNG\r\n\x1a\n".b, media_type: "image/png")

        expect { Squishling.record_outcome(request_id: "a.1", chosen: { priority: image }) }
          .to raise_error(Squishling::ConfigurationError, /chosen: can't hold a file/)
      end

      it "opens nothing: a Pathname, an IO, and a binary String are refused, not read and sent" do
        Tempfile.create("outcome") do |file|
          file.write("the ssn")
          file.flush
          [Pathname(file.path), file, StringIO.new("the ssn"), "\x89PNG\r\n\x1a\n".b].each do |value|
            expect { Squishling.record_outcome(request_id: "a.1", chosen: { priority: value }) }
              .to raise_error(Squishling::ConfigurationError, /record_outcome chosen: /) { |error|
                expect(error.message).not_to include("the ssn")
              }
          end
        end
        expect(agent.outcomes).to be_empty
      end

      it "never calls an upload-shaped object, which an input would download" do
        upload = Class.new do
          def self.to_s = "Upload"

          def download = raise("opened")
          def read = raise("opened")
          def content_type = "text/plain"
          def original_filename = "a.txt"
        end.new

        expect { Squishling.record_outcome(request_id: "a.1", chosen: upload) }
          .to raise_error(Squishling::ConfigurationError, /Upload can't be sent as JSON/)
      end

      it "reads a Pathname as an input does, and refuses it unread with read_files: false" do
        Tempfile.create("outcome") do |file|
          file.write("the text")
          file.flush
          path = Pathname(file.path)

          expect(Squishling::Payload.jsonify({ note: path }, "input")).to eq({ "note" => "the text" })
          expect { Squishling::Payload.jsonify({ note: path }, "input", read_files: false) }
            .to raise_error(Squishling::ConfigurationError, /Pathname can't be sent as JSON/)
        end
      end

      it "sends a Struct, a Set and a Time as data" do
        member = Struct.new(:priority, :team)
        Squishling.record_outcome(request_id: "a.1", chosen: member.new("low", nil),
          apprentice: { tags: Set[1], at: Time.utc(2026, 1, 1) })

        expect(sole(agent.outcomes)).to have_attributes(chosen: { "priority" => "low", "team" => nil },
          apprentice: { "tags" => [1], "at" => "2026-01-01 00:00:00 UTC" })
      end

      it "lets an error raised by the app's own to_squishling propagate" do
        model.define_method(:to_squishling) { raise ArgumentError, "mine" }

        expect { Squishling.record_outcome(request_id: "a.1", chosen: model.new) }
          .to raise_error(ArgumentError, "mine")
      end

      it "takes an answer right at the size limit and refuses one a byte over, for either argument" do
        max = Squishling::OuterLoopAgent::MAX_REPORTED_OUTPUT_BYTES
        fits = { "team" => "x" * (max - '{"team":""}'.bytesize) }
        over = { "team" => "x" * (max - '{"team":""}'.bytesize + 1) }

        Squishling.record_outcome(request_id: "a.1", chosen: fits, apprentice: fits)
        expect(sole(agent.outcomes).chosen).to eq(fits)

        expect { Squishling.record_outcome(request_id: "a.1", chosen: over) }
          .to raise_error(Squishling::ConfigurationError, /record_outcome chosen: is over #{max} bytes/)
        expect { Squishling.record_outcome(request_id: "a.1", chosen: fits, apprentice: over) }
          .to raise_error(Squishling::ConfigurationError, /record_outcome apprentice: is over #{max} bytes/) { |error|
            expect(error.message).not_to include("xxxx")
          }
        expect(agent.outcomes.size).to eq(1)
      end
    end

    it "refuses a person that isn't a String or an Integer" do
      expect { Squishling.record_outcome(request_id: "a.1", chosen: { priority: "low" }, person: Object.new) }
        .to raise_error(Squishling::ConfigurationError, /person: must be a String or Integer/)
    end

    it "refuses invalid UTF-8 bytes in a binary person id without reporting the outcome" do
      person = "sample-\xFF".b.freeze

      expect { Squishling.record_outcome(request_id: "a.1", chosen: { priority: "low" }, person:) }
        .to raise_error(Squishling::ConfigurationError, /person: must be valid text/) do |error|
          expect(error.message).not_to include("sample-")
        end
      expect(agent.outcomes).to be_empty
    end

    it "refuses a person that is not text a client id can hold, without echoing it" do
      ["\xFF", "a\nb", "zero\u200Bwidth", "x" * 251].each do |person|
        expect { Squishling.record_outcome(request_id: "a.1", chosen: { priority: "low" }, person:) }
          .to raise_error(Squishling::ConfigurationError, /person: must be valid text of at most 250 characters/)
      end
    end
  end

  describe "without an outer-loop agent that takes outcomes" do
    it "does nothing when the outer-loop agent is off" do
      Squishling.configure { |config| config.outer_loop_agent = false }

      expect(Squishling.record_outcome(request_id: "a.1", chosen: { priority: "low" })).to be_nil
    end

    it "does nothing for an agent with no outcome method" do
      plain = Object.new.tap { |object| object.define_singleton_method(:around) { |_call, &block| block.call } }
      Squishling.configure { |config| config.outer_loop_agent = plain }

      expect(Squishling.record_outcome(request_id: "a.1", chosen: { priority: "low" })).to be_nil
    end

    it "does nothing when Coolhand isn't loaded" do
      expect(Squishling.record_outcome(request_id: "a.1", chosen: { priority: "low" })).to be_nil
    end
  end

  describe "with Squishling::Testing" do
    before { Squishling.configure { |config| config.outer_loop_agent = agent } }

    it "reports a person's choice against the request the apprentice's report named, after a retry" do
      fake_squishling do |script|
        # The first reply fails the schema, so the accepted request is the second.
        script.apprentice.reply({ priority: 1 }, { priority: "low", team: nil })
      end
      capture = with_apprentice { klass.call(text: "site down") }
      report = sole(capture.reports)

      expect(report.metadata[:request_id]).to end_with(".2")
      Squishling.record_outcome(request_id: report.metadata[:request_id], chosen: report.ruby, apprentice: report.llm)

      expect(sole(agent.outcomes)).to have_attributes(
        request_id: report.metadata[:request_id],
        chosen: { "priority" => "high", "team" => nil },
        apprentice: { "priority" => "low", "team" => nil }
      )
    end

    it "is passed on by the outer-loop agent Testing installs, whichever id names the call" do
      fake_squishling { |script| script.apprentice.reply(priority: "low", team: nil) }
      with_apprentice { klass.call(text: "site down") }

      Squishling.record_outcome(request_id: "a.1", chosen: { priority: "high", team: nil })
      Squishling.record_outcome(call_id: "ticket-123", chosen: { priority: "high", team: nil })

      expect(agent.outcomes).to match(
        [
          have_attributes(request_id: "a.1", call_id: nil, chosen: { "priority" => "high", "team" => nil }),
          have_attributes(request_id: nil, call_id: "ticket-123", chosen: { "priority" => "high", "team" => nil })
        ]
      )
    end
  end
end
