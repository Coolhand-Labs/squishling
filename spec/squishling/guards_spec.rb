# frozen_string_literal: true

require "logger"

RSpec.describe Squishling::Guards do
  describe ".blank" do
    subject(:guard) { described_class.blank(:document) }

    it "is truthy for nil, an empty String, and a whitespace-only String" do
      expect([nil, "", "  ", " \n\t ", "\u00A0"].map { |value| guard.call(document: value) }).to all(be(true))
    end

    it "is falsy for text, and for a missing input reads as nil" do
      expect(guard.call(document: "Total: 1")).to be(false)
      expect(guard.call(other: "x")).to be(true)
    end

    it "is falsy for a value that isn't a String or nil" do
      expect(guard.call(document: 0)).to be(false)
    end

    it "is truthy for text that is invalid in its encoding, rather than raising" do
      expect(guard.call(document: "ab\xFF")).to be(true)
    end

    it "is truthy for text it can't compare with its pattern, rather than raising" do
      expect(guard.call(document: "  ".encode("UTF-16LE"))).to be(true)
    end

    it "labels itself, and accepts the input's name as a String" do
      expect(guard.label).to eq("blank :document")
      expect(described_class.blank("document").input).to eq(:document)
    end

    it "refuses an input name that isn't a Symbol or String" do
      expect { described_class.blank(42) }.to raise_error(Squishling::ConfigurationError, /Symbol, got 42/)
      expect { described_class.blank("") }.to raise_error(Squishling::ConfigurationError, /Symbol/)
    end
  end

  describe ".unrecognized_lines" do
    subject(:guard) do
      described_class.unrecognized_lines(:document, known: [/\AInvoice #/, /\ATotal: /, /\ANet Payable: /])
    end

    let(:invoice) { "Invoice #42\nTotal: 15,379.05 USD\nNet Payable: 15,354.05 USD\n" }

    it "is falsy when every non-blank line matches a known pattern" do
      expect(guard.call(document: invoice)).to be(false)
    end

    it "skips blank lines, whatever the line ending" do
      expect(guard.call(document: "Invoice #1\r\n\r\n  \n\nTotal: 5\r\n")).to be(false)
      expect(guard.call(document: "")).to be(false)
    end

    it "is truthy when one line matches none of them" do
      rebate = "Invoice #42\nTotal: 15,379.05 USD\nVolume rebate: -25.00\nNet Payable: 15,354.05 USD\n"

      expect(guard.call(document: rebate)).to be(true)
    end

    it "matches each line on its own, so an anchored pattern can't be satisfied by a later line" do
      expect(guard.call(document: "Invoice #1\n  Total: 5")).to be(true)
      expect(guard.call(document: "Hello\nTotal: 5")).to be(true)
    end

    it "starts a new line at a lone carriage return, a vertical tab, a form feed, and the Unicode line breaks" do
      ["\r", "\v", "\f", "\u0085", "\u2028", "\u2029"].each do |break_|
        expect(guard.call(document: "Total: 1#{break_}Volume rebate: -25")).to be(true)
        expect(guard.call(document: "Total: 1#{break_}Net Payable: 1")).to be(false)
      end
    end

    it "fails closed on an input that isn't a String" do
      expect([nil, 12, ["Total: 1"], { total: 1 }].map { |value| guard.call(document: value) }).to all(be(true))
      expect(guard.call(other: "Total: 1")).to be(true)
    end

    it "fails closed on text that is invalid in its encoding, rather than raising" do
      expect(guard.call(document: "Total: \xFF")).to be(true)
    end

    it "fails closed on text whose encoding its patterns can't be compared with" do
      accented = described_class.unrecognized_lines(:document, known: [/é/])

      expect(accented.call(document: "caf\xC3\xA9".b)).to be(true)
      expect(guard.call(document: "Total: 1".encode("UTF-16LE"))).to be(true)
    end

    it "labels itself" do
      expect(guard.label).to eq("unrecognized_lines :document")
    end

    it "takes known: as a single Regexp" do
      single = described_class.unrecognized_lines(:document, known: /\A(Invoice #|Total: )/)

      expect(single.known).to eq([/\A(Invoice #|Total: )/])
      expect(single.call(document: "Invoice #1\nTotal: 5")).to be(false)
      expect(single.call(document: "Invoice #1\nVolume rebate: -25")).to be(true)
    end

    it "takes known: as a Hash of name to Regexp, using the values, so a parser's own table can be shared" do
      table = { number: /\AInvoice # *(?<value>\S+)/, total: /\ATotal: *(?<value>[\d,.]+)/ }.freeze
      shared = described_class.unrecognized_lines(:document, known: table)

      expect(shared.known).to eq(table.values)
      expect(shared.call(document: "Invoice # 42\nTotal: 15,379.05")).to be(false)
      expect(shared.call(document: "Invoice # 42\nVolume rebate: -25.00")).to be(true)
    end

    it "refuses known: patterns that aren't a Regexp or a non-empty Array or Hash of them, without echoing them" do
      [nil, [], {}, "Total", ["Total: "], { total: "Total: " }, 42].each do |known|
        expect { described_class.unrecognized_lines(:document, known:) }
          .to raise_error(Squishling::ConfigurationError, /known:.*Regexp/) do |error|
            expect(error.message).not_to include("Total")
          end
      end
    end

    it "names the position of a value that isn't a Regexp, in an Array or a Hash" do
      expect { described_class.unrecognized_lines(:document, known: [/a/, :b]) }
        .to raise_error(Squishling::ConfigurationError, /position 2/)
      expect { described_class.unrecognized_lines(:document, known: { a: /a/, b: nil }) }
        .to raise_error(Squishling::ConfigurationError, /position 2/)
    end

    it "is frozen, with a known: list the caller can't change, from a Hash too" do
      table = { a: /a/ }
      from_hash = described_class.unrecognized_lines(:text, known: table)
      table[:b] = /b/

      expect(from_hash.known).to eq([/a/])
      expect(from_hash.known).to be_frozen
    end

    it "is frozen, with a known: list the caller can't change" do
      patterns = [/a/]
      built = described_class.unrecognized_lines(:text, known: patterns)
      patterns << /b/

      expect(built).to be_frozen
      expect(built.known).to eq([/a/])
      expect(built.known).to be_frozen
    end
  end

  describe ".normalize" do
    it "leaves nil to inherit, makes false an empty set, and wraps one callable" do
      guard = ->(**) { true }

      expect(described_class.normalize(nil, "x")).to be_nil
      expect(described_class.normalize(false, "x")).to eq([])
      expect(described_class.normalize(guard, "x")).to eq([guard])
      expect(described_class.normalize([guard, described_class.blank(:a)], "x").size).to eq(2)
    end

    it "refuses an empty Array" do
      expect { described_class.normalize([], "squish when:") }
        .to raise_error(Squishling::ConfigurationError, /needs a guard, a block, or false/)
    end

    it "refuses anything that isn't callable, by class only" do
      expect { described_class.normalize(true, "squish when:") }
        .to raise_error(Squishling::ConfigurationError, "squish when: must be callable (or false), got true")
      expect { described_class.normalize([->(**) {}, "secret text"], "squish when:") }
        .to raise_error(Squishling::ConfigurationError, /an instance of String at position 2/) do |error|
          expect(error.message).not_to include("secret")
        end
    end
  end

  describe "routing" do
    let(:log) { StringIO.new }
    let(:llm) { { "invoice_number" => "LLM", "total" => 1.0 } }
    let(:known) { [/\AInvoice #/, /\ATotal: /] }

    # rubocop:disable-next Lint/NestedMethodDefinition
    def parser(&body)
      squishling_class do
        purpose "Extract the invoice fields."
        output_schema do
          string :invoice_number
          number :total
        end
        def self.to_s = "InvoiceParser"
        class_eval(&body) if body

        def call(document:, vendor: "acme") = { invoice_number: vendor, total: document.length }
      end
    end

    before { Squishling.configure { |c| c.logger = Logger.new(log) } }

    it "stacks squish_when declarations in a class, so each one applies" do
      klass = parser do
        squish_when Squishling::Guards.blank(:document)
        squish_when { |vendor: nil, **| vendor == "globex" }
      end
      chats = stub_llm(llm, llm, llm)

      expect(klass.call(document: "x").squished?).to be(false)
      expect(klass.call(document: " ").squished?).to be(true)
      expect(klass.call(document: "x", vendor: "globex").squished?).to be(true)
      expect(chats.size).to eq(2)
    end

    it "takes guards, then a block, in one declaration, and runs them in order until one is truthy" do
      order = []
      first = lambda { |**|
        order << :first
        false
      }
      second = lambda { |**|
        order << :second
        true
      }
      klass = parser do
        squish_when(first, second) { |**| order << :block }
      end
      stub_llm(llm)

      expect(klass.call(document: "x").squished?).to be(true)
      expect(order).to eq(%i[first second])
    end

    it "runs a guard that is a plain callable object, and a block against the instance" do
      checker = Class.new { def call(vendor: nil, **) = vendor == "globex" }.new
      klass = parser do
        squish_when checker
        squish_when { @elastic }
        def initialize(elastic: false) = @elastic = elastic
      end
      stub_llm(llm, llm)

      expect(klass.new.call(document: "x").squished?).to be(false)
      expect(klass.new.call(document: "x", vendor: "globex").squished?).to be(true)
      expect(klass.new(elastic: true).call(document: "x").squished?).to be(true)
    end

    it "is replaced, whole, by a subclass that declares any guard, and inherited by one that declares none" do
      base = parser { squish_when Squishling::Guards.blank(:document) }
      replaced = Class.new(base) { squish_when { |vendor: nil, **| vendor == "globex" } }
      inherited = Class.new(base)
      stub_llm(llm, llm, llm)

      expect(replaced.call(document: " ").squished?).to be(false)
      expect(replaced.call(document: "x", vendor: "globex").squished?).to be(true)
      expect(inherited.call(document: " ").squished?).to be(true)
      expect(base.call(document: "x").squished?).to be(false)
    end

    it "is cleared by squish_when false, in the class and for a subclass of it" do
      base = parser { squish_when Squishling::Guards.blank(:document) }
      cleared = Class.new(base) { squish_when false }
      restacked = parser do
        squish_when Squishling::Guards.blank(:document)
        squish_when false
        squish_when { |vendor: nil, **| vendor == "globex" }
      end
      stub_llm(llm)

      expect(cleared.call(document: " ").squished?).to be(false)
      expect(restacked.call(document: " ").squished?).to be(false)
      expect(restacked.call(document: "x", vendor: "globex").squished?).to be(true)
    end

    it "needs a guard, a block, or false" do
      expect { parser { squish_when } }
        .to raise_error(Squishling::ConfigurationError, /squish_when needs a guard, a block, or false/)
      expect { parser { squish_when nil } }.to raise_error(Squishling::ConfigurationError, /needs a guard/)
      expect { parser { squish_when [] } }.to raise_error(Squishling::ConfigurationError, /needs a guard/)
      expect { parser { squish_when "blank" } }
        .to raise_error(Squishling::ConfigurationError, /must be callable/)
    end

    it "lets a method's when: take an array, a callable, or false, replacing the class's guards" do
      klass = parser do
        squish_when { |**| true }
        squish :listed, when: [Squishling::Guards.blank(:document), ->(vendor: nil, **) { vendor == "globex" }]
        squish :single, when: Squishling::Guards.blank(:document)
        squish :none, when: false
        squish :inherited
        %i[listed single none inherited].each do |name|
          define_method(name) { |document:, vendor: "acme"| { invoice_number: vendor, total: document.length } }
        end
      end
      stub_llm(llm, llm, llm, llm)

      expect(klass.new.listed(document: "x").squished?).to be(false)
      expect(klass.new.listed(document: "x", vendor: "globex").squished?).to be(true)
      expect(klass.new.single(document: " ").squished?).to be(true)
      expect(klass.new.none(document: " ").squished?).to be(false)
      expect(klass.new.inherited(document: "x").squished?).to be(true)
    end

    it "logs the guard that fired, never the input" do
      klass = parser do
        squish_when Squishling::Guards.blank(:document)
        squish_when Squishling::Guards.unrecognized_lines(:document, known: [/\AInvoice #/])
      end
      stub_llm(llm)

      klass.call(document: "Invoice #1\nSECRET_LINE")

      expect(log.string).to include("InvoiceParser#call -> LLM (guard: unrecognized_lines :document)")
      expect(log.string).not_to include("SECRET_LINE")
    end

    it "names a block by where it was written" do
      klass = parser { squish_when { |**| true } }
      stub_llm(llm)

      klass.call(document: "x")

      expect(log.string).to match(/-> LLM \(guard: squish_when block \(.*guards_spec\.rb:\d+\)\)/)
    end

    it "lets what a guard raises reach the caller as it is" do
      boom = Class.new(StandardError)
      klass = parser { squish_when { |**| raise boom, "SECRET" } }
      stub_llm(llm)

      expect { klass.call(document: "x") }.to raise_error(boom, "SECRET")
    end

    it "sends an unrecognized document to the LLM and a recognized one through the hardened path" do
      patterns = known
      klass = parser { squish_when Squishling::Guards.unrecognized_lines(:document, known: patterns) }
      chats = stub_llm(llm)

      expect(klass.call(document: "Invoice #1\nTotal: 5").squished?).to be(false)
      expect(klass.call(document: "Invoice #1\nTotal: 5\nVolume rebate: -25.00").squished?).to be(true)
      expect(chats.size).to eq(1)
    end

    it "leaves a guarded call without an apprentice run" do
      reports = []
      klass = parser do
        squishling apprentice_mode: { report: ->(**report) { reports << report } }
        squish_when Squishling::Guards.blank(:document)
      end
      chats = stub_llm(llm)

      expect(klass.call(document: " ").squished?).to be(true)
      expect(chats.size).to eq(1)
      expect(reports).to be_empty
    end
  end

  describe "verification" do
    def messages(klass) = Squishling.verify(klass).problems.map(&:to_s)

    def klass_with(&body)
      squishling_class do
        squishling model: "claude-haiku-4-5", purpose: "Triage."
        squish(:triage) { string :team }
        class_eval(&body)
      end
    end

    before do
      Squishling::ClassRegistry.reset!
      Squishling.config.adapter = FakeAdapter.new
    end

    it "finds the built-in guards sound when they read an input the method has" do
      klass = klass_with do
        squish_when Squishling::Guards.blank(:document)
        squish_when Squishling::Guards.unrecognized_lines(:document, known: [/\AA/])
        def triage(document:); end
      end

      expect(Squishling.verify(klass)).to be_ok
    end

    it "reports a built-in guard that reads an input the method doesn't have" do
      klass = klass_with do
        squish_when Squishling::Guards.blank(:body)
        def triage(document:); end
      end

      expect(messages(klass).join).to include("guard blank :body reads body:, which is not an input of the method")
    end

    it "accepts any input when the method takes **" do
      klass = klass_with do
        squish_when Squishling::Guards.blank(:body)
        def triage(**); end
      end

      expect(Squishling.verify(klass)).to be_ok
    end

    it "numbers the guards when there are several, and checks callables other than Procs" do
      callable = Class.new { def call(level:, **) = level }.new
      klass = klass_with do
        squish_when { |ticket:| ticket }
        squish_when callable
        def triage(ticket:); end
      end

      problems = messages(klass).join("\n")
      expect(problems).to include("squish_when guard 2 requires level:")
      expect(problems).not_to include("guard 1")
    end

    it "reads a Method object's own keywords" do
      checker = Object.new
      def checker.check(level:, **) = level
      klass = klass_with do
        squish_when checker.method(:check)
        def triage(ticket:); end
      end

      expect(messages(klass).join).to include("squish_when requires level:")
    end

    it "checks a method's when: guards too" do
      klass = squishling_class do
        squishling model: "claude-haiku-4-5", purpose: "Triage."
        squish :triage, when: [->(level:, **) { level }] do
          string :team
        end
        def triage(ticket); end
      end

      expect(messages(klass).join).to include("squish_when requires level:")
    end
  end
end
