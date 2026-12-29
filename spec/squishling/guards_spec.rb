# frozen_string_literal: true

require "logger"

RSpec.describe Squishling::Guards do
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

    context "when a known: pattern takes too long on a line" do
      # A backreference defeats Ruby's linear-time matching, so this takes exponential time without a timeout.
      let(:slow) { /\A((a+)+)\2\z/ }
      let(:hostile) { "#{'a' * 40}b" }
      let(:log) { StringIO.new }

      before do
        stub_const("Squishling::Guards::MATCH_TIMEOUT", 0.05)
        Squishling.configure { |config| config.logger = Logger.new(log) }
      end

      it "fails closed, so the call goes to the LLM, instead of hanging or raising" do
        guard = described_class.unrecognized_lines(:document, known: [slow])

        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        fired = guard.call(document: hostile)

        expect(fired).to be(true)
        expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be < 5
      end

      it "logs the guard that ran out of time, never the line" do
        described_class.unrecognized_lines(:document, known: [slow]).call(document: hostile)

        expect(log.string).to include("unrecognized_lines :document", "ran out of time")
        expect(log.string).not_to include(hostile)
      end

      it "gives each pattern a timeout without changing the caller's own Regexp" do
        guard = described_class.unrecognized_lines(:document, known: slow)

        expect(guard.known.map(&:timeout)).to eq([0.05])
        expect(guard.known).to eq([slow])
        expect(slow.timeout).to be_nil
      end

      it "keeps each pattern's flags and encoding, and takes a Hash's values" do
        originals = [/é/i, /x y/xm, /a/n, /\p{L}/]
        guard = described_class.unrecognized_lines(:document, known: originals.to_h { |re| [re.source, re] })

        expect(guard.known).to eq(originals)
        expect(guard.known.map(&:options)).to eq(originals.map(&:options))
        expect(guard.known.map(&:encoding)).to eq(originals.map(&:encoding))
        expect(guard.known).to all(be_frozen)
      end

      it "uses the app's Regexp.timeout when it is shorter" do
        stub_const("Squishling::Guards::MATCH_TIMEOUT", 5.0)
        allow(Regexp).to receive(:timeout).and_return(0.2)

        expect(described_class.unrecognized_lines(:document, known: /a/).known.first.timeout).to eq(0.2)
      end

      it "keeps a timeout the pattern already has" do
        own = Regexp.new("a", timeout: 3.0)

        expect(described_class.unrecognized_lines(:document, known: own).known.first.timeout).to eq(3.0)
      end

      it "doesn't change the answer for a pattern that matches in time" do
        guard = described_class.unrecognized_lines(:document, known: [/\ATotal: /])

        expect(guard.call(document: "Total: 1")).to be(false)
        expect(guard.call(document: "Rebate: 1")).to be(true)
      end
    end

    it "labels itself, and accepts the input's name as a String" do
      expect(guard.label).to eq("unrecognized_lines :document")
      expect(described_class.unrecognized_lines("document", known: /a/).input).to eq(:document)
    end

    it "refuses an input name that isn't a Symbol or String" do
      expect { described_class.unrecognized_lines(42, known: /a/) }
        .to raise_error(Squishling::ConfigurationError, /Symbol, got 42/)
      expect { described_class.unrecognized_lines("", known: /a/) }
        .to raise_error(Squishling::ConfigurationError, /Symbol/)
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

  describe "#label" do
    it "names a guard of an anonymous subclass instead of raising" do
      anonymous = Class.new(described_class::UnrecognizedLines).new(:document, known: /a/)

      expect(anonymous.label).to eq("unrecognized_lines :document")
    end
  end

  describe ".unknown_keys" do
    subject(:guard) { described_class.unknown_keys(:payload, known: %i[total currency]) }

    it "is falsy when every key is known, whether it is a Symbol or a String, and for an empty Hash" do
      expect(guard.call(payload: { total: 1, "currency" => "USD" })).to be(false)
      expect(guard.call(payload: {})).to be(false)
    end

    it "is truthy when a key is not known" do
      expect(guard.call(payload: { total: 1, discount: 5 })).to be(true)
    end

    it "fails closed on an input that isn't a Hash, and on a key that isn't a Symbol or String" do
      expect([nil, "total", [:total], 5].map { |value| guard.call(payload: value) }).to all(be(true))
      expect(guard.call(other: {})).to be(true)
      expect(guard.call(payload: { 1 => "x" })).to be(true)
    end

    it "takes known: as a Set, or a Hash whose keys are the names, so a parser's own table can be shared" do
      fields = { total: /\d+/, currency: /[A-Z]{3}/ }.freeze

      expect(described_class.unknown_keys(:payload, known: Set[:total]).call(payload: { total: 1 })).to be(false)
      shared = described_class.unknown_keys(:payload, known: fields)
      expect(shared.known).to eq(%w[total currency])
      expect(shared.call(payload: { total: 1, tax: 2 })).to be(true)
    end

    it "copies the names too, so changing one in place later changes nothing" do
      name = +"total"
      built = described_class.unknown_keys(:payload, known: [name])
      name << "s"

      expect(built.known).to eq(["total"])
      expect(built.call(payload: { total: 1 })).to be(false)
    end

    it "is truthy for an input that is a BasicObject, rather than raising" do
      expect(described_class.unknown_keys(:payload, known: [:a]).call(payload: BasicObject.new)).to be(true)
    end

    it "is frozen, with a known list the caller can't change, and labels itself" do
      names = [:a]
      built = described_class.unknown_keys(:payload, known: names)
      names << :b

      expect(built).to be_frozen
      expect(built.known).to eq(["a"])
      expect(built.known).to be_frozen
      expect(built.label).to eq("unknown_keys :payload")
    end

    it "refuses known: that isn't a non-empty Array, Set, or Hash of names, without echoing it" do
      [nil, [], {}, Set.new, "total", 42].each do |known|
        expect { described_class.unknown_keys(:payload, known:) }
          .to raise_error(Squishling::ConfigurationError, /known:.*names/) do |error|
            expect(error.message).not_to include("total")
          end
      end
      expect { described_class.unknown_keys(:payload, known: [:a, 2]) }
        .to raise_error(Squishling::ConfigurationError, /Symbols or Strings, but position 2/)
    end
  end

  describe ".violates" do
    subject(:guard) { described_class.violates(:country, allowed: %w[US CA]) }

    it "is falsy for an allowed value and truthy for any other" do
      expect(guard.call(country: "US")).to be(false)
      expect(guard.call(country: "FR")).to be(true)
    end

    it "is truthy for a missing input and for nil, unless nil is allowed" do
      expect(guard.call(other: "US")).to be(true)
      expect(guard.call(country: nil)).to be(true)
      expect(described_class.violates(:country, allowed: ["US", nil]).call(country: nil)).to be(false)
    end

    it "takes a Set or a Range, and is truthy for a value a Range can't compare" do
      expect(described_class.violates(:level, allowed: Set[1, 2]).call(level: 2)).to be(false)
      range = described_class.violates(:amount, allowed: 0..100)

      expect(range.call(amount: 50)).to be(false)
      expect(range.call(amount: 101)).to be(true)
      expect([nil, "50", :fifty].map { |value| range.call(amount: value) }).to all(be(true))
    end

    it "copies the allowed values too, so changing one in place later changes nothing" do
      value = +"US"
      built = described_class.violates(:country, allowed: [value])
      value << "X"

      expect(built.allowed).to eq(["US"])
      expect(built.call(country: "US")).to be(false)
    end

    it "is truthy, rather than raising, for an endless Range of Strings" do
      range = described_class.violates(:code, allowed: ("a"..))

      expect(range.call(code: "b")).to be(false)
      expect(range.call(code: 5)).to be(true)
    end

    it "is frozen, with an allowed list the caller can't change, and labels itself" do
      list = %w[US]
      built = described_class.violates(:country, allowed: list)
      list << "CA"

      expect(built).to be_frozen
      expect(built.allowed).to eq(%w[US])
      expect(built.allowed).to be_frozen
      expect(built.label).to eq("violates :country")
    end

    it "refuses allowed: that isn't a non-empty Array or Set, or a Range, without echoing it" do
      [nil, [], Set.new, "US", { us: 1 }].each do |allowed|
        expect { described_class.violates(:country, allowed:) }
          .to raise_error(Squishling::ConfigurationError, /allowed:.*Range/) do |error|
            expect(error.message).not_to include("US")
          end
      end
    end
  end

  describe ".violates, for values it can't compare" do
    it "is truthy, rather than raising, for a BasicObject against an Array, a Set, and a Range" do
      [%w[US], Set["US"], 0..10, ("a".."z"), ("a"..)].each do |allowed|
        guard = described_class.violates(:x, allowed:)

        expect(guard.call(x: BasicObject.new)).to be(true)
      end
    end

    it "is truthy for a Range value, which is not a member of the allowed Range" do
      expect(described_class.violates(:x, allowed: 0..10).call(x: 2..3)).to be(true)
    end
  end

  describe ".unexpected_type" do
    subject(:guard) { described_class.unexpected_type(:amount, Integer, Float) }

    it "is truthy, rather than raising, for a BasicObject" do
      expect(described_class.unexpected_type(:amount, Integer).call(amount: BasicObject.new)).to be(true)
    end

    it "is falsy for an instance of any of the types, subclasses included" do
      expect([1, 2.5].map { |value| guard.call(amount: value) }).to all(be(false))
      expect(described_class.unexpected_type(:amount, Numeric).call(amount: 3r)).to be(false)
    end

    it "is truthy for anything else, a missing input and nil included" do
      expect(["1", :one, [1], nil].map { |value| guard.call(amount: value) }).to all(be(true))
      expect(guard.call(other: 1)).to be(true)
    end

    it "is falsy for nil when NilClass is one of the types, and takes a Module" do
      expect(described_class.unexpected_type(:amount, Integer, NilClass).call(amount: nil)).to be(false)
      expect(described_class.unexpected_type(:items, Enumerable).call(items: [1])).to be(false)
    end

    it "is frozen, and labels itself" do
      expect(guard).to be_frozen
      expect(guard.types).to eq([Integer, Float])
      expect(guard.types).to be_frozen
      expect(guard.label).to eq("unexpected_type :amount")
    end

    it "needs at least one Class or Module, and refuses anything else, by position" do
      expect { described_class.unexpected_type(:amount) }
        .to raise_error(Squishling::ConfigurationError, /at least one Class or Module/)
      expect { described_class.unexpected_type(:amount, Integer, "Float") }
        .to raise_error(Squishling::ConfigurationError, /Classes or Modules, but position 2/)
    end
  end

  describe ".normalize" do
    it "leaves nil to inherit, makes false an empty set, and wraps one callable" do
      guard = ->(**) { true }

      expect(described_class.normalize(nil, "x")).to be_nil
      expect(described_class.normalize(false, "x")).to eq([])
      expect(described_class.normalize(guard, "x")).to eq([guard])
      expect(described_class.normalize([guard, described_class.unrecognized_lines(:a, known: /a/)], "x").size).to eq(2)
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
        squish_when Squishling::Guards.unrecognized_lines(:document, known: /\Ax/)
        squish_when { |vendor: nil, **| vendor == "globex" }
      end
      chats = stub_llm(llm, llm, llm)

      expect(klass.call(document: "x").squished?).to be(false)
      expect(klass.call(document: "y").squished?).to be(true)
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
      base = parser { squish_when Squishling::Guards.unrecognized_lines(:document, known: /\Ax/) }
      replaced = Class.new(base) { squish_when { |vendor: nil, **| vendor == "globex" } }
      inherited = Class.new(base)
      stub_llm(llm, llm, llm)

      expect(replaced.call(document: "y").squished?).to be(false)
      expect(replaced.call(document: "x", vendor: "globex").squished?).to be(true)
      expect(inherited.call(document: "y").squished?).to be(true)
      expect(base.call(document: "x").squished?).to be(false)
    end

    it "is cleared by squish_when false, in the class and for a subclass of it" do
      base = parser { squish_when Squishling::Guards.unrecognized_lines(:document, known: /\Ax/) }
      cleared = Class.new(base) { squish_when false }
      restacked = parser do
        squish_when Squishling::Guards.unrecognized_lines(:document, known: /\Ax/)
        squish_when false
        squish_when { |vendor: nil, **| vendor == "globex" }
      end
      stub_llm(llm)

      expect(cleared.call(document: "y").squished?).to be(false)
      expect(restacked.call(document: "y").squished?).to be(false)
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
        only_x = Squishling::Guards.unrecognized_lines(:document, known: /\Ax/)
        globex = ->(vendor: nil, **) { vendor == "globex" }
        squish :listed, when: [only_x, globex]
        squish :single, when: only_x
        squish :none, when: false
        squish :inherited
        %i[listed single none inherited].each do |name|
          define_method(name) { |document:, vendor: "acme"| { invoice_number: vendor, total: document.length } }
        end
      end
      stub_llm(llm, llm, llm, llm)

      expect(klass.new.listed(document: "x").squished?).to be(false)
      expect(klass.new.listed(document: "x", vendor: "globex").squished?).to be(true)
      expect(klass.new.single(document: "y").squished?).to be(true)
      expect(klass.new.none(document: "y").squished?).to be(false)
      expect(klass.new.inherited(document: "x").squished?).to be(true)
    end

    it "logs the guard that fired, never the input" do
      klass = parser do
        squish_when Squishling::Guards.unrecognized_lines(:document, known: /\Ax/)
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
        squish_when Squishling::Guards.unrecognized_lines(:document, known: /\Ax/)
      end
      chats = stub_llm(llm)

      expect(klass.call(document: "y").squished?).to be(true)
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
        squish_when Squishling::Guards.unrecognized_lines(:document, known: [/\AA/])
        def triage(document:); end
      end

      expect(Squishling.verify(klass)).to be_ok
    end

    it "reports each kind of built-in guard that reads an input the method doesn't have" do
      klass = klass_with do
        squish_when Squishling::Guards.unknown_keys(:payload, known: [:a])
        squish_when Squishling::Guards.violates(:country, allowed: [1])
        squish_when Squishling::Guards.unexpected_type(:amount, Integer)
        def triage(document:); end
      end

      expect(messages(klass).size).to eq(3)
      expect(messages(klass).join("\n")).to include("unknown_keys :payload", "violates :country",
        "unexpected_type :amount")
    end

    it "reports a built-in guard that reads an input the method doesn't have" do
      klass = klass_with do
        squish_when Squishling::Guards.unrecognized_lines(:body, known: /a/)
        def triage(document:); end
      end

      expect(messages(klass).join)
        .to include("guard unrecognized_lines :body reads body:, which is not an input of the method")
    end

    it "accepts any input when the method takes **" do
      klass = klass_with do
        squish_when Squishling::Guards.unrecognized_lines(:body, known: /a/)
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
