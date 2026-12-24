# frozen_string_literal: true

require "squishling/testing"

RSpec.describe Squishling::Testing::Unread do
  include Squishling::Testing::RSpec

  # Reads the first Total line and skips everything else.
  let(:loose) do
    parser_class { |document| document[/^Total: ([\d.]+)$/, 1] }
  end
  # Answers only a document that is a Total line and nothing else.
  let(:strict) do
    parser_class { |document| document[/\ATotal: ([\d.]+)\z/, 1] }
  end
  # Answers everything, and keeps what it was given.
  let(:seen) { [] }
  let(:recording) do
    log = seen
    parser_class do |document|
      log << document
      "1"
    end
  end
  let(:calls) { [{ document: "Total: 12.50" }, { document: "Total: 8.00" }] }

  def parser_class(options = {}, &read)
    Class.new do
      include Squishling

      squishling(model: "test-model", **options)
      purpose "Extract the invoice total."
      output_schema { number :total }

      def self.to_s = "Parser"

      define_method(:read_total, &read)

      def call(document:)
        total = read_total(document)
        total ? result(total: total.to_f) : squish!
      end
    end
  end

  describe ".check" do
    it "counts the copies the Ruby path still answered, with examples" do
      report = Squishling::Testing.unread(loose, calls, field: :document)

      # Two calls of one line: two added lines each (still answered), and two sentences on the Total line (not).
      expect(report.to_h.except(:examples)).to eq(served: 4, refused: 4, raised: 0)
      expect(report.tried).to eq(8)
      expect(report.examples.first).to eq("Total: 12.50\nNote: see the correction sent separately.")
      expect(report.examples.size).to eq(3)
      expect(report.to_s).to eq("Ruby still answered 4 of 8 copies with text it had never seen (0 raised)")
    end

    it "counts a copy that raises to the caller on its own" do
      raising = parser_class { |document| document.lines.one? ? document[/[\d.]+/] : raise(ArgumentError, "two lines") }
      todo = parser_class { |document| document.lines.one? ? document[/[\d.]+/] : raise(NotImplementedError, "todo") }

      [raising, todo].each do |klass|
        expect(described_class.check(klass, calls, field: :document).to_h.except(:examples))
          .to eq(served: 4, refused: 0, raised: 4)
      end
    end

    it "adds text after every line and every sentence of the input" do
      described_class.check(recording, [{ document: "Hello. Total due\n\nBye" }], field: :document, lines: ["L"],
        sentences: ["S."])

      expect(seen.drop(1)).to eq([
        "Hello. Total due\nL\n\nBye", "Hello. Total due\n\nL\nBye", "Hello. Total due\n\nBye\nL",
        "Hello. S. Total due\n\nBye", "Hello. Total due S.\n\nBye", "Hello. Total due\n\nBye S."
      ])
    end

    it "leaves out calls the Ruby path doesn't answer as recorded" do
      report = described_class.check(strict, [*calls, { document: "scanned text" }], field: :document)

      expect(report.to_h.except(:examples)).to eq(served: 0, refused: 8, raised: 0)
    end

    it "refuses a set-up that would test nothing" do
      { [] => /non-empty Array/, [{ document: "scanned text" }] => /answers none of the 1 calls/,
        [{ document: " " }] => /non-blank UTF-8 String :document/, [{ text: "Total: 1" }] => /String :document/,
        [{ document: "Total: 1 \xFF" }] => /UTF-8 String/ }
        .each do |bad, message|
          expect { described_class.check(loose, bad, field: :document) }
            .to raise_error(Squishling::Testing::SetupError, message)
        end
      expect { described_class.check(loose, calls, field: :document, lines: [], sentences: []) }
        .to raise_error(Squishling::Testing::SetupError, /at least one line or sentence/)
    end

    it "doesn't hide an error a recorded call raises" do
      broken = parser_class { |_document| raise ArgumentError, "boom" }

      expect { described_class.check(broken, calls, field: :document) }.to raise_error(ArgumentError, "boom")
    end

    it "counts a hand-off as refused whatever the method raises after it, and doesn't run squish_fallback" do
      ran = false
      strict.squish_fallback { |_error, **| ran = true }
      wrapping = Class.new(strict) do
        def call(document:)
          super
        rescue StandardError
          raise ArgumentError, "unreadable"
        end
      end

      [strict, wrapping].each do |klass|
        report = described_class.check(klass, [*calls, { document: "scanned text" }], field: :document)
        expect(report.to_h.except(:examples)).to eq(served: 0, refused: 8, raised: 0)
      end
      expect(ran).to be(false)
    end

    it "gives every run its own copy, so a path that changes its input is still caught" do
      slicing = parser_class { |document| document.slice!(/^Total: ([\d.]+)$/, 1) }
      recorded = [{ document: +"Total: 12.50\nThanks" }]

      expect(described_class.check(slicing, recorded, field: :document, sentences: []).served).to eq(4)
      expect(recorded).to eq([{ document: "Total: 12.50\nThanks" }])
    end

    it "keeps CRLF line endings" do
      described_class.check(recording, [{ document: "A\r\nB" }], field: :document, lines: ["L"], sentences: ["S."])

      expect(seen.drop(1)).to eq(["A\r\nL\r\nB", "A\r\nB\r\nL", "A S.\r\nB", "A\r\nB S."])
    end

    it "checks a method other than call, and refuses one that isn't squished" do
      klass = Class.new do
        include Squishling

        squish(:parse, purpose: "Extract the invoice total.", model: "test-model") { number :total }

        def self.to_s = "Parser"

        def parse(document:) = result(total: document[/^Total: ([\d.]+)$/, 1].to_f)
        def helper(document:) = document
      end

      expect(described_class.check(klass, calls, field: :document, method: :parse).served).to eq(8)
      expect { described_class.check(klass, calls, field: :document, method: :helper) }
        .to raise_error(Squishling::Error, "Parser#helper is not squished")
    end

    it "takes a receiver for a class whose constructor takes arguments" do
      klass = Class.new(loose) { def initialize(vendor) = @vendor = vendor }

      expect(described_class.check(klass, calls, field: :document, receiver: klass.new("acme")).served).to eq(4)
    end

    it "runs only the method as declared while an experiment is on, and reports no exposure" do
      exposures = []
      agent = Class.new { def around(_call) = yield }.new
      agent.define_singleton_method(:experiment) { |exposure| exposures << exposure }
      Squishling.configure { |config| config.outer_loop_agent = agent }
      klass = parser_class { |_document| "1" }
      klass.squish_experiment(:all_llm) do
        hypothesis "The LLM reads more of the document", raises: :feedback
        window ends_at: Time.now + 86_400
        challenger traffic_percent: 99, squish: true
      end

      expect(described_class.check(klass, calls, field: :document).served).to eq(8)
      expect(exposures).to eq([])
      expect(Squishling.config.experiments_enabled).to be(true)
    end

    it "makes no shadow run in apprentice mode, and puts the adapter and the setting back" do
      reports = []
      klass = parser_class(apprentice_mode: { report: ->(**report) { reports << report } }) { |_document| "1" }
      fake = fake_squishling

      expect(described_class.check(klass, calls, field: :document).served).to eq(8)
      expect(reports).to eq([])
      expect(fake.requests).to eq([])
      expect(Squishling.config.adapter).to equal(fake)
      expect(Squishling.config.apprentice_enabled).to be(true)
    end
  end

  describe "#assert_no_unread_text" do
    it "passes when every copy goes to the LLM" do
      expect { assert_no_unread_text strict, calls, field: :document }.not_to raise_error
    end

    it "fails with the counts and an example" do
      expect { assert_no_unread_text loose, calls, field: :document }
        .to raise_error(RSpec::Expectations::ExpectationNotMetError, /answered 4 of 8 .*\nTotal: 12\.50\nNote: see/)
    end
  end
end
