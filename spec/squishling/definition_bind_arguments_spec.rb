# frozen_string_literal: true

require "squishling/testing"

RSpec.describe Squishling::Definition, "#bind_arguments" do
  def klass_with(route: true, &body)
    Class.new do
      include Squishling

      purpose "Echo."
      output_schema { string :value }
      squish_when { |**| true } if route
      class_eval(&body) if body
    end
  end

  def sent_arguments(klass, *args, **kwargs)
    chats = stub_llm({ "value" => "ok" })
    klass.new.call(*args, **kwargs)
    JSON.parse(chats.first.messages.first).fetch("arguments")
  end

  it "names an anonymous splat's values :args" do
    klass = klass_with { def call(*) = nil }

    expect(sent_arguments(klass, 1, "two")).to eq("args" => [1, "two"])
  end

  it "names a splat's values after the parameter" do
    klass = klass_with { def call(*items) = items }

    expect(sent_arguments(klass, 1, 2)).to eq("items" => [1, 2])
  end

  it "binds required and optional positionals before the splat takes the rest" do
    klass = klass_with { def call(first, second = nil, *) = [first, second] }

    expect(sent_arguments(klass, "a", "b", "c", "d")).to eq("first" => "a", "second" => "b", "args" => %w[c d])
  end

  it "binds a supplied optional only after reserving the required tail" do
    klass = klass_with do
      def call(first = "default", tail) = [first, tail] # rubocop:disable Style/OptionalArguments
    end

    expect(sent_arguments(klass, "T")).to eq("tail" => "T")
    expect(sent_arguments(klass, "F", "T")).to eq("first" => "F", "tail" => "T")
  end

  it "reserves trailing positionals across a leading argument, optional and named splat" do
    klass = klass_with do
      def call(head, mid = nil, *items, left, right) # rubocop:disable Style/OptionalArguments
        [head, mid, items, left, right]
      end
    end

    expect(sent_arguments(klass, 1, 2, nil)).to eq("head" => 1, "items" => [], "left" => 2, "right" => nil)
    expect(sent_arguments(klass, 1, 2, 3, 4, 5, 6))
      .to eq("head" => 1, "mid" => 2, "items" => [3, 4], "left" => 5, "right" => 6)
  end

  it "routes on the tail after an anonymous splat" do
    klass = klass_with(route: false) do
      squish_when { |tail:, **| tail == "T" }
      def call(*, tail) = { value: tail }
    end

    expect(sent_arguments(klass, "T")).to eq("args" => [], "tail" => "T")
    expect(klass.new.call("R").value).to eq("R")
  end

  it "hands off the same trailing value that the implementation received" do
    klass = klass_with(route: false) do
      squish_when { false }
      def call(*items, tail) = squish!(context: { ruby_values: [items, tail] })
    end
    chats = stub_llm({ "value" => "ok" })

    klass.new.call(1, 2)

    expect(JSON.parse(chats.first.messages.first)).to eq(
      "arguments" => { "items" => [1], "tail" => 2 }, "context" => { "ruby_values" => [[1], 2] }
    )
  end

  it "keeps numbering destructured parameters across a rest" do
    klass = klass_with { def call((a, b), *rest, (c, d)) = [a, b, rest, c, d] }

    expect(sent_arguments(klass, 1, 2, 3, 4)).to eq("arg0" => 1, "rest" => [2, 3], "arg1" => 4)
  end

  it "decrements the surplus once per supplied optional" do
    klass = klass_with do
      def call(first = nil, second = nil, tail) = [first, second, tail] # rubocop:disable Style/OptionalArguments
    end

    expect(sent_arguments(klass, 1)).to eq("tail" => 1)
    expect(sent_arguments(klass, 1, 2)).to eq("first" => 1, "tail" => 2)
    expect(sent_arguments(klass, 1, 2, 3)).to eq("first" => 1, "second" => 2, "tail" => 3)
  end

  it "keeps the tail a positional when keywords are declared and given" do
    klass = klass_with { def call(*items, tail, flag: false) = [items, tail, flag] }

    expect(sent_arguments(klass, 1, { a: 2 }, flag: true))
      .to eq("items" => [1], "tail" => { "a" => 2 }, "flag" => true)
  end

  it "binds the leading required parameters when given too few arguments" do
    klass = klass_with { def call(head, *items, tail) = [head, items, tail] }
    inputs = klass.squishling_definition(:call).bind_arguments([1], {})

    expect(inputs).to eq(head: 1, items: [])
  end

  it "binds a trailing required positional in the preview, validation and fallback helpers" do
    klass = klass_with do
      squish_validate { |result, tail:, **| result.value == tail.to_s ? nil : "bad" }
      squish_fallback { |_error, tail:, **| { value: tail.to_s } }
      def call(*items, tail) = [items, tail]
    end

    preview = Squishling::Testing.preview(klass, args: [1, 2])

    expect(JSON.parse(preview[:user_message]).fetch("arguments")).to eq("items" => [1], "tail" => 2)
    expect(Squishling::Testing.fallback_for(klass, Squishling::LLMError.new("x"), args: [1, 2]).value).to eq("2")
    expect(Squishling::Testing.validate(klass, { "value" => "2" }, args: [1, 2])).to eq([])
    expect(Squishling::Testing.validate(klass, { "value" => "9" }, args: [1, 2])).not_to eq([])
  end

  it "sends an empty list for an anonymous splat given no arguments" do
    klass = klass_with { def call(*) = nil }

    expect(sent_arguments(klass)).to eq("args" => [])
  end

  it "merges keyword arguments with an anonymous splat's values" do
    klass = klass_with { def call(*, **) = nil }

    expect(sent_arguments(klass, 1, tone: "formal")).to eq("args" => [1], "tone" => "formal")
  end

  it "binds bare keywords to the last positional when the method declares no keywords" do
    required = klass_with { def call(opts) = opts }
    optional = klass_with { def call(first, opts = {}) = [first, opts] }

    expect(sent_arguments(required, a: 1, b: 2)).to eq("opts" => { "a" => 1, "b" => 2 })
    expect(sent_arguments(required, { a: 1, b: 2 })).to eq("opts" => { "a" => 1, "b" => 2 })
    expect(sent_arguments(optional, "x", first: 1)).to eq("first" => "x", "opts" => { "first" => 1 })
  end

  it "binds bare keywords to a splat, or to the required tail after it" do
    splat = klass_with { def call(*items) = items }
    tail = klass_with { def call(*items, tail) = [items, tail] }

    expect(sent_arguments(splat, 1, a: 2)).to eq("items" => [1, { "a" => 2 }])
    expect(sent_arguments(tail, 1, a: 2)).to eq("items" => [1], "tail" => { "a" => 2 })
  end

  it "routes and hands off bare keywords as the Hash the implementation received" do
    klass = klass_with(route: false) do
      squish_when { |opts:| opts.key?(:squish) }
      def call(opts) = { value: opts.inspect }
    end
    handoff = klass_with(route: false) do
      squish_when { false }
      def call(opts) = squish!(context: { ruby_value: opts })
    end
    chats = stub_llm({ "value" => "ok" }, { "value" => "ok" })

    expect(klass.new.call(a: 1).value).to eq({ a: 1 }.inspect)
    expect(klass.new.call(squish: 1).value).to eq("ok")
    handoff.new.call(a: 1)
    expect(JSON.parse(chats.last.messages.first))
      .to eq("arguments" => { "opts" => { "a" => 1 } }, "context" => { "ruby_value" => { "a" => 1 } })
  end

  it "keeps keywords on their own names when no positional can take them" do
    bare = klass_with { def call = nil }
    refusing = klass_with { def call(opts = {}, **nil) = opts }

    expect(sent_arguments(bare, tone: "formal")).to eq("tone" => "formal")
    expect(sent_arguments(refusing, tone: "formal")).to eq("tone" => "formal")
    expect(sent_arguments(klass_with, tone: "formal")).to eq("tone" => "formal")
  end

  it "binds a plain required positional by its parameter name" do
    klass = klass_with { def call(first) = first }

    expect(sent_arguments(klass, "a")).to eq("first" => "a")
  end

  it "names positionals arg0, arg1 when their parameters have no name" do
    klass = klass_with { def call(first, (second, third)) = [first, second, third] }

    expect(sent_arguments(klass, "a", [1, 2])).to eq("first" => "a", "arg0" => [1, 2])
  end

  it "keeps later arguments on their own names when an unnamed parameter comes first or in the middle" do
    leading = klass_with { def call((a, b), second) = [a, b, second] }
    middle = klass_with { def call(first, (a, b), third) = [first, a, b, third] }

    expect(sent_arguments(leading, [1, 2], "x")).to eq("arg0" => [1, 2], "second" => "x")
    expect(sent_arguments(middle, "f", [1, 2], "t")).to eq("first" => "f", "arg0" => [1, 2], "third" => "t")
  end

  it "routes an anonymous splat method to the LLM when its implementation is missing" do
    klass = Class.new do
      include Squishling

      purpose "Echo."
      output_schema { string :value }
      def call(*) = raise(NotImplementedError)
    end
    chats = stub_llm({ "value" => "ok" })

    expect(klass.new.call(1, 2).value).to eq("ok")
    expect(JSON.parse(chats.first.messages.first)).to eq("arguments" => { "args" => [1, 2] })
  end

  describe "a keyword named like a positionally bound input" do
    def refusal(klass, *args, **kwargs)
      klass.new.call(*args, **kwargs)
    rescue Squishling::InputRejectedError => e
      e
    end

    it "is refused for a Symbol key, naming the input and neither value" do
      klass = klass_with { def call(text, **opts) = [text, opts] }

      error = refusal(klass, "positional-secret", text: "keyword-secret")

      expect(error).to be_a(Squishling::InputRejectedError)
      expect(error.message).to eq(
        "#{klass}#call: arguments.text: a keyword has the same name as this positional input"
      )
      expect(error.rejections.map(&:path)).to eq(["arguments.text"])
      expect(error.message).not_to include("secret")
    end

    it "is refused for a String key, quoting only the developer's own parameter name" do
      klass = klass_with { def call(text, **opts) = [text, opts] }

      error = refusal(klass, "positional-secret", **{ "text" => "keyword-secret" })

      expect(error.rejections.map(&:path)).to eq(["arguments.text"])
      expect(error.message).not_to include("secret")
    end

    it "is refused for an optional positional that was given, and lists every clash" do
      klass = klass_with { def call(first, second = nil, **opts) = [first, second, opts] }

      error = refusal(klass, 1, 2, first: 3, "second" => 4)

      expect(error.rejections.map(&:path)).to eq(%w[arguments.first arguments.second])
    end

    it "is refused for a splat's own name, and for an unnamed positional's arg0" do
      splat = klass_with { def call(*items, **opts) = [items, opts] }
      unnamed = klass_with { def call((a, b), **opts) = [a, b, opts] }
      anonymous = klass_with { def call(*, **opts) = opts }

      expect(refusal(splat, 1, items: 2).rejections.map(&:path)).to eq(["arguments.items"])
      expect(refusal(unnamed, [1, 2], arg0: 3).rejections.map(&:path)).to eq(["arguments.arg0"])
      expect(refusal(anonymous, 1, args: 2).rejections.map(&:path)).to eq(["arguments.args"])
    end

    it "is refused for a splat's name even when the splat got no values, once per input" do
      klass = klass_with { def call(*items, **opts) = [items, opts] }

      expect(refusal(klass, items: 2).rejections.map(&:path)).to eq(["arguments.items"])
      expect(refusal(klass, 1, **{ "items" => 2, items: 3 }).rejections.map(&:path)).to eq(["arguments.items"])
    end

    it "is refused for a stub whose implementation is only NotImplementedError" do
      klass = Class.new do
        include Squishling

        purpose "Echo."
        output_schema { string :value }
        def call(*, **) = raise(NotImplementedError)
      end

      expect(refusal(klass, 1, args: 2).rejections.map(&:path)).to eq(["arguments.args"])
    end

    it "does not refuse keys that aren't named like an input, whatever their type" do
      klass = klass_with { def call(text, **opts) = [text, opts] }
      inputs = klass.squishling_definition(:call).bind_arguments(["a"], { 1 => 2, nil => 3 })

      expect(inputs).to eq(text: "a", 1 => 2, nil => 3)
    end

    it "is refused before the guard and the hardened path run, and squish_fallback does not absorb it" do
      ran = []
      klass = klass_with(route: false) do
        squish_when do |**|
          ran << :guard
          false
        end
        squish_fallback { |_error, **| { value: "fallback" } }
        define_method(:call) do |text, **|
          ran << :hardened
          { value: text }
        end
      end

      expect { klass.new.call("a", text: "b") }.to raise_error(Squishling::InputRejectedError)
      expect(ran).to eq([])
      expect(klass.new.call("a", other: "b").value).to eq("a")
      expect(ran).to eq(%i[guard hardened])
    end

    it "is reported by the testing helpers as it is by a call" do
      klass = klass_with do
        squish_fallback { |_error, **| { value: "fallback" } }
        def call(text, **) = text
      end
      clash = { args: ["a"], text: "b" }

      expect { Squishling::Testing.preview(klass, **clash) }.to raise_error(Squishling::InputRejectedError, /text/)
      expect { Squishling::Testing.validate(klass, {}, **clash) }.to raise_error(Squishling::InputRejectedError, /text/)
      expect { Squishling::Testing.fallback_for(klass, Squishling::LLMError.new("x"), **clash) }
        .to raise_error(Squishling::InputRejectedError, /text/)
    end

    it "leaves every call that does not clash exactly as before" do
      declared = klass_with { def call(text, tone: "plain", **opts) = [text, tone, opts] }
      folded = klass_with { def call(text, opts = {}) = [text, opts] }
      keywords_only = klass_with { def call(text:, **opts) = [text, opts] }

      expect(sent_arguments(declared, "a", tone: "formal", extra: 1))
        .to eq("text" => "a", "tone" => "formal", "extra" => 1)
      expect(sent_arguments(declared, "a", tone: "formal")).to eq("text" => "a", "tone" => "formal")
      expect(sent_arguments(folded, "a", text: 1)).to eq("text" => "a", "opts" => { "text" => 1 })
      expect(sent_arguments(keywords_only, text: "a", other: 1)).to eq("text" => "a", "other" => 1)
    end

    it "does not refuse a **opts keyword named like a different keyword parameter" do
      klass = klass_with { def call(text, tone: "plain", **opts) = [text, tone, opts] }
      inputs = klass.squishling_definition(:call).bind_arguments(["a"], { tone: "formal" })

      expect(inputs).to eq(text: "a", tone: "formal")
    end
  end
end
