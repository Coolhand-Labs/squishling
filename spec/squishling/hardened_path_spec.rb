# frozen_string_literal: true

RSpec.describe Squishling::HardenedPath do
  # A parser whose hardened returns the record's first field, or a hash the schema rejects. The body can add
  # declarations and redefine #call.
  def parser(&)
    Class.new do
      include Squishling

      purpose "Parse the record."
      output_schema { string :name }

      def call(record:)
        record.include?(",") ? { name: record.split(",").first } : { nope: record }
      end

      class_eval(&) if block_given?
    end
  end

  def context_of(chat) = payload_of(chat)["context"]

  # The first user message's JSON body, without the note that opens it on a hand-off.
  def payload_of(chat) = JSON.parse(Squishling::FailureContext.strip(chat.messages.first))

  describe "by default" do
    it "keeps a valid hardened return in Ruby, without a call" do
      chats = stub_llm

      result = parser.call(record: "Ada,1815")

      expect(result.name).to eq("Ada")
      expect(result.squished?).to be(false)
      expect(chats).to be_empty
    end

    it "raises when the schema rejects the hardened return, as it always has" do
      chats = stub_llm

      expect { parser.call(record: "Ada") }.to raise_error(Squishling::InvalidOutputError, /Deterministic/)
      expect(chats).to be_empty
    end

    it "raises what the Ruby raises, rather than handing it to the LLM" do
      chats = stub_llm
      klass = parser { def call(*) = raise(ArgumentError, "no comma") }

      expect { klass.call(record: "Ada") }.to raise_error(ArgumentError, "no comma")
      expect(chats).to be_empty
    end

    it "does not judge the hardened return with squish_validate" do
      chats = stub_llm
      klass = parser do
        squish_validate { |_result, **| "never fine" }

        def call(*) = { name: "ada" }
      end

      expect(klass.call(record: "x").squished?).to be(false)
      expect(chats).to be_empty
    end
  end

  describe "squish_validate both_paths:" do
    # hardened returns the record as the name; the check wants it capitalized.
    def checked(both_paths: nil, &)
      checker = ->(result, **) { "name must be capitalized" unless result.name.match?(/\A[A-Z]/) }
      Class.new do
        include Squishling

        purpose "Parse the record."
        output_schema { string :name }
        squish_validate(both_paths:, &checker)
        class_eval(&) if block_given?

        def call(record:) = { name: record }
      end
    end

    it "hands a hardened return the check rejects to the LLM, with the draft and the problems" do
      chats = stub_llm({ "name" => "Ada" })

      klass = checked(both_paths: true)
      result = klass.call(record: "ada")

      expect(result.squished?).to be(true)
      expect(result.name).to eq("Ada")
      expect(result.class).to eq(klass.call(record: "Grace").class)
      payload = payload_of(chats.first)
      expect(payload["hardened_failure_result"]).to eq("name" => "ada")
      expect(payload["hardened_failure_messages"]).to eq(["name must be capitalized"])
      expect(payload.keys.first(2)).to eq(%w[hardened_failure_messages hardened_failure_result])
      expect(payload).not_to have_key("context")
    end

    it "keeps a hardened return the check accepts in Ruby" do
      chats = stub_llm

      expect(checked(both_paths: true).call(record: "Ada").squished?).to be(false)
      expect(chats).to be_empty
    end

    it "hands off a hardened return the schema rejects, with or without a check declared" do
      chats = stub_llm({ "name" => "Ada" })
      klass = parser { squish_validate(both_paths: true) }

      result = klass.call(record: "Ada")

      expect(result.squished?).to be(true)
      expect(payload_of(chats.first)["hardened_failure_result"]).to eq("nope" => "Ada")
      expect(payload_of(chats.first)["hardened_failure_messages"]).to all(be_a(String))
    end

    it "is switched on for every class by config.validate_both_paths" do
      Squishling.config.validate_both_paths = true
      stub_llm({ "name" => "Ada" })

      expect(checked.call(record: "ada").squished?).to be(true)
    end

    it "is overridden by the class, in either direction" do
      Squishling.config.validate_both_paths = true
      chats = stub_llm

      expect(checked(both_paths: false).call(record: "ada").squished?).to be(false)
      expect(chats).to be_empty

      Squishling.config.validate_both_paths = false
      stub_llm({ "name" => "Ada" })
      expect(checked(both_paths: true).call(record: "ada").squished?).to be(true)
    end

    it "lets a subclass change only the scope, keeping the check" do
      parent = checked(both_paths: false)
      child = Class.new(parent) { squish_validate(both_paths: true) }
      stub_llm({ "name" => "Ada" })

      expect(child.call(record: "ada").squished?).to be(true)
    end

    it "checks the LLM's answer with the same rules, keeping the Ruby failure as the cause when it fails" do
      stub_llm({ "name" => "grace" })

      expect { checked(both_paths: true).call(record: "ada") }
        .to raise_error(Squishling::InvalidOutputError, /LLM/) { |error|
          expect(error.errors).to eq(["name must be capitalized"])
          expect(error.cause).to be_a(Squishling::InvalidOutputError)
          expect(error.cause.message).to include("Deterministic")
        }
    end

    it "goes to squish_fallback when the LLM fails, and the fallback's return is not judged" do
      stub_llm("not json")
      klass = checked(both_paths: true) { squish_fallback { |_error, **| { name: "fallback" } } }

      result = klass.call(record: "ada")

      expect(result.name).to eq("fallback")
      expect(result.squished?).to be(false)
    end

    it "lets exceptions from the check itself propagate, not hand off" do
      chats = stub_llm
      klass = Class.new(checked(both_paths: true)) do
        squish_validate(both_paths: true) { |_result, **| raise IOError, "lookup down" }
      end

      expect { klass.call(record: "ada") }.to raise_error(IOError, "lookup down")
      expect(chats).to be_empty
    end

    it "lets a NotImplementedError from the check itself propagate, not route to the LLM" do
      chats = stub_llm
      klass = Class.new(checked(both_paths: true)) do
        squish_validate(both_paths: true) { |_result, **| raise NotImplementedError, "todo" }
      end

      expect { klass.call(record: "ada") }.to raise_error(NotImplementedError, "todo")
      expect(chats).to be_empty
    end

    it "does not validate what squish! already returned" do
      calls = 0
      stub_llm({ "name" => "Ada" })
      klass = parser do
        squish_validate(both_paths: true) { |_result, **| (calls += 1) && nil }

        def call(*)
          raise ArgumentError, "no"
        rescue ArgumentError
          squish!
        end
      end

      klass.call(record: "Ada")

      expect(calls).to eq(1) # the LLM's output, once
    end

    it "needs a boolean" do
      expect { checked(both_paths: :yes) }.to raise_error(Squishling::ConfigurationError, /both_paths:/)
      expect { Squishling.config.validate_both_paths = "yes" }
        .to raise_error(Squishling::ConfigurationError, /validate_both_paths/)
    end

    it "explains the hand-off in the user message, ahead of the input, and leaves the system prompt as it is" do
      chats = stub_llm({ "name" => "Ada" }, { "name" => "Ada" })
      klass = parser do
        append_to_purpose "Names come first."
        squish_validate(both_paths: true)
        squish_when { |record:| record == "route" }
      end

      klass.call(record: "Ada")     # handed off: the hardened return was rejected
      klass.call(record: "route")   # routed by a block: nothing to explain

      message = chats.first.messages.first
      expect(message).to start_with(Squishling::FailureContext::NOTE)
      expect(message).to match(/\n\n\{"hardened_failure_messages"/)
      expect(chats.first.instructions).not_to include("hardened")
      expect(chats.last.messages.first).to start_with('{"arguments"')
      expect(chats.first.instructions).to eq(chats.last.instructions)
    end

    it "says the class's source is in the system prompt only when it is" do
      chats = stub_llm({ "name" => "Ada" }, { "name" => "Ada" })

      parser { squish_validate(both_paths: true) }.call(record: "Ada")
      parser do
        append_to_purpose "The code:", self
        squish_validate(both_paths: true)
      end.call(record: "Ada")

      expect(chats.first.messages.first).not_to include(Squishling::FailureContext::SOURCE_NOTE)
      expect(chats.last.messages.first).to include(Squishling::FailureContext::SOURCE_NOTE)
    end

    it "sends only the first part of a large draft" do
      chats = stub_llm({ "name" => "Ada" })

      parser do
        squish_validate(both_paths: true)
        define_method(:call) { |record:| { name: record, extra: record } }
      end.call(record: "x" * 5_000)

      draft = payload_of(chats.first)["hardened_failure_result"]
      expect(draft).to be_a(String)
      expect(draft.size).to be <= Squishling::Invoker::MAX_FORWARDED_CHARS + 3
    end

    it "caps the problems like the LLM path does" do
      chats = stub_llm({ "name" => "Ada" })

      parser do
        squish_validate(both_paths: true)
        def call(*) = { name: "x", **(1..60).to_h { |index| [:"extra#{index}", index] } }
      end.call(record: "Ada")

      problems = payload_of(chats.first)["hardened_failure_messages"]
      expect(problems.size).to eq(Squishling::FailureContext::DEFAULT_MAX_MESSAGES + 1)
      expect(problems.last).to match(/\.\.\. and \d+ more messages/)
    end

    it "leaves out a draft JSON can't represent" do
      chats = stub_llm({ "name" => "Ada" })

      parser do
        squish_validate(both_paths: true)
        def call(*) = { name: Float::NAN }
      end.call(record: "Ada")

      expect(payload_of(chats.first)).to have_key("hardened_failure_messages")
      expect(payload_of(chats.first)).not_to have_key("hardened_failure_result")
    end

    it "leaves out a draft that isn't plain data, rather than serializing it with its own to_json" do
      chats = stub_llm({ "name" => "Ada" })
      account = Class.new { def to_json(*) = '{"token":"sk-123"}' }

      parser do
        squish_validate(both_paths: true)
        define_method(:call) { |*| account.new }
      end.call(record: "Ada")

      expect(payload_of(chats.first)).not_to have_key("hardened_failure_result")
      expect(chats.first.messages.first).not_to include("sk-123")
    end

    it "leaves out a draft with an object nested in it that isn't plain data" do
      chats = stub_llm({ "name" => "Ada" })
      account = Class.new { def to_json(*) = '{"token":"sk-123"}' }

      parser do
        squish_validate(both_paths: true)
        define_method(:call) { |*| { name: 5, extra: account.new } }
      end.call(record: "Ada")

      expect(payload_of(chats.first)).not_to have_key("hardened_failure_result")
      expect(chats.first.messages.first).not_to include("sk-123")
    end

    it "does not hand off what only looks like its own rejection: another squished object's" do
      inner = parser
      chats = stub_llm
      outer = Class.new(parser) do
        squish_validate(both_paths: true)
        define_method(:call) { |record:| inner.call(record:) }
      end

      expect { outer.call(record: "no comma") }.to raise_error(Squishling::InvalidOutputError, /Deterministic/)
      expect(chats).to be_empty
    end
  end

  describe "what a hand-off goes through" do
    let(:rejecting) do
      parser do
        squish_validate(both_paths: true)
        squish_context :tier

        def tier = "gold"
      end
    end

    it "sends squish_context next to the draft, and everything through the sanitizer" do
      chats = stub_llm({ "name" => "Ada" })
      klass = Class.new(rejecting) do
        squish_sanitize { |value:, **| value == "Ada" ? "[NAME]" : value }
      end

      klass.call(record: "Ada")

      expect(context_of(chats.first)).to include("tier" => "gold")
      expect(payload_of(chats.first)["hardened_failure_result"]).to eq("nope" => "[NAME]")
      expect(chats.first.messages.first).not_to include('"Ada"')
    end

    it "tells an outer-loop agent the call was handed off" do
      stub_llm({ "name" => "Ada" })
      handed_off = []
      agent = Object.new
      agent.define_singleton_method(:around) do |call, &request|
        handed_off << call.handed_off
        request.call
      end
      Squishling.config.outer_loop_agent = agent

      rejecting.call(record: "Ada")

      expect(handed_off).to eq([true])
    end

    it "logs the rejection without its content" do
      logger = instance_double(Logger, debug: nil)
      allow(logger).to receive(:warn)
      Squishling.config.logger = logger
      stub_llm({ "name" => "Ada" })

      rejecting.call(record: "Ada")

      expect(logger).to have_received(:warn).with(/hardened output rejected, handing off/)
    end

    it "does not run squish_validate on a class with no schema" do
      calls = 0
      klass = Class.new do
        include Squishling

        purpose "x"
        squish_validate(both_paths: true) { |*| (calls += 1) && "never" }

        def call(*) = { anything: 1 }
      end

      expect(klass.call).to eq(anything: 1)
      expect(calls).to eq(0)
    end

    it "keeps a rejection from a class with no purpose as the InvalidOutputError" do
      chats = stub_llm
      klass = Class.new do
        include Squishling

        output_schema { string :name }
        squish_validate(both_paths: true)

        def call(*) = { nope: 1 }
      end

      expect { klass.call }.to raise_error(Squishling::InvalidOutputError, /Deterministic/)
      expect(chats).to be_empty
    end
  end

  describe "next to squish_rescue" do
    let(:klass) do
      parser do
        squish_validate(both_paths: true)
        squish_rescue ArgumentError

        def call(record:)
          raise ArgumentError, "no comma" unless record.include?(",")

          record.start_with?("bad") ? { nope: record } : { name: record.split(",").first }
        end
      end
    end

    it "hands a raised error to the LLM through squish_rescue, and a rejected return through both_paths" do
      chats = stub_llm({ "name" => "A" }, { "name" => "B" })

      expect(klass.call(record: "Ada").squished?).to be(true)
      expect(klass.call(record: "bad,1").squished?).to be(true)
      expect(context_of(chats.first)).to eq("error" => { "class" => "ArgumentError", "message" => "no comma" })
      expect(payload_of(chats.last).keys).to eq(%w[hardened_failure_messages hardened_failure_result arguments])
    end

    it "keeps a valid return in Ruby" do
      chats = stub_llm

      expect(klass.call(record: "Ada,1").squished?).to be(false)
      expect(chats).to be_empty
    end

    it "does not hand off an error nobody declared" do
      chats = stub_llm
      other = parser do
        squish_validate(both_paths: true)
        def call(*) = raise(KeyError, "missing")
      end

      expect { other.call(record: "x") }.to raise_error(KeyError)
      expect(chats).to be_empty
    end
  end

  describe "a squish! in the method's own code" do
    # Calls squish!, then returns what the block makes of its answer; the check wants a capitalized name.
    def reshaping(both_paths: true, checks: nil, &reshape)
      Class.new do
        include Squishling

        purpose "Parse the record."
        output_schema { string :name }
        squish_validate(both_paths:) do |result, **|
          checks&.push(result.name)
          "must be capitalized" unless result.name.match?(/\A[A-Z]/)
        end
        define_method(:call) { |record:| yield(squish!, record) }
      end
    end

    it "does not judge again what squish! returned untouched" do
      checks = []
      chats = stub_llm({ "name" => "Ada" })

      result = reshaping(checks:) { |answer, _| answer }.call(record: "x")

      expect(result.squished?).to be(true)
      expect(chats.size).to eq(1)
      expect(checks).to eq(["Ada"]) # the LLM's output, once
    end

    it "raises a changed return the rules reject, without a second request" do
      chats = stub_llm({ "name" => "Ada" })
      klass = reshaping { |answer, _| { name: answer.name.downcase } }

      expect { klass.call(record: "x") }.to raise_error(Squishling::InvalidOutputError, /Deterministic/) { |error|
        expect(error.errors).to eq(["must be capitalized"])
        expect(error.raw.name).to eq("ada")
      }
      expect(chats.size).to eq(1)
    end

    it "judges a value the method makes of its own after squish!" do
      chats = stub_llm({ "name" => "Ada" })
      klass = reshaping { |_answer, record| { name: record } }

      expect { klass.call(record: "bad") }.to raise_error(Squishling::InvalidOutputError, /Deterministic/)
      expect(chats.size).to eq(1)
    end

    it "accepts a changed return the rules accept" do
      stub_llm({ "name" => "Ada" })

      result = reshaping { |answer, _| { name: "#{answer.name} Lovelace" } }.call(record: "x")

      expect(result.name).to eq("Ada Lovelace")
    end

    it "judges the answer copied out as a Hash, since it is no longer the answer itself" do
      stub_llm({ "name" => "Ada" })
      checks = []

      expect(reshaping(checks:) { |answer, _| answer.to_h }.call(record: "x").name).to eq("Ada")
      expect(checks).to eq(%w[Ada Ada])
    end

    it "holds a changed return to a field's validate: rule too" do
      stub_llm({ "name" => "Ada" })
      klass = Class.new do
        include Squishling

        purpose "Parse the record."
        output_schema { string :name, validate: ->(value, **) { "not short" if value.size > 3 } }
        squish_validate(both_paths: true)
        def call(*) = { **squish!.to_h, name: "Adalovelace" }
      end

      expect { klass.call(record: "x") }.to raise_error(Squishling::InvalidOutputError, /Deterministic/) { |error|
        expect(error.errors).to eq(["name: not short"])
      }
    end

    it "holds only the schema to a changed return when both_paths is off" do
      stub_llm({ "name" => "Ada" })
      klass = reshaping(both_paths: false) { |answer, _| { name: answer.name.downcase } }

      expect(klass.call(record: "x").name).to eq("ada")

      stub_llm({ "name" => "Ada" })
      expect { reshaping(both_paths: false) { |_, _| { nope: 1 } }.call(record: "x") }
        .to raise_error(Squishling::InvalidOutputError, /Deterministic/)
    end

    it "is switched on by config.validate_both_paths" do
      Squishling.config.validate_both_paths = true
      stub_llm({ "name" => "Ada" })
      klass = reshaping(both_paths: nil) { |answer, _| { name: answer.name.downcase } }

      expect { klass.call(record: "x") }.to raise_error(Squishling::InvalidOutputError, /Deterministic/)
    end

    it "does not give the rejection to squish_fallback, which covers the LLM path only" do
      stub_llm({ "name" => "Ada" })
      fallbacks = []
      klass = reshaping { |answer, _| { name: answer.name.downcase } }
      klass.squish_fallback { |error, **| (fallbacks << error) && { name: "Fallback" } }

      expect { klass.call(record: "x") }.to raise_error(Squishling::InvalidOutputError, /Deterministic/)
      expect(fallbacks).to be_empty
    end

    it "treats the same way a schema-invalid changed return, which raised before" do
      stub_llm({ "name" => "Ada" })
      fallbacks = []
      klass = reshaping(both_paths: false) { |_, _| { nope: 1 } }
      klass.squish_fallback { |error, **| (fallbacks << error) && { name: "Fallback" } }

      expect { klass.call(record: "x") }.to raise_error(Squishling::InvalidOutputError, /Deterministic/)
      expect(fallbacks).to be_empty
    end

    it "keeps a squish_fallback's return schema-only, returned as it came or reshaped" do
      stub_llm("not json")
      klass = reshaping { |answer, _| answer }
      klass.squish_fallback { |_error, **| { name: "fallback" } }

      result = klass.call(record: "x")
      expect(result.name).to eq("fallback")
      expect(result.squished?).to be(false)

      stub_llm("not json")
      reshaped = reshaping { |answer, _| { name: answer.name } } # "fallback" would fail the capitalization rule
      reshaped.squish_fallback { |_error, **| { name: "fallback" } }
      expect(reshaped.call(record: "x").name).to eq("fallback")
    end

    it "lets exceptions from the rules propagate unwrapped" do
      stub_llm({ "name" => "Ada" })
      klass = reshaping { |answer, _| { name: answer.name } }
      klass.squish_validate(both_paths: true) { |_result, **| raise IOError, "lookup down" }

      expect { klass.call(record: "x") }.to raise_error(IOError, "lookup down")
    end

    it "leaves what a squish_rescue handed off alone" do
      checks = []
      chats = stub_llm({ "name" => "Ada" })
      klass = parser do
        squish_validate(both_paths: true) { |result, **| (checks << result.name) && nil }
        squish_rescue ArgumentError
        def call(*) = raise(ArgumentError, "no")
      end

      expect(klass.call(record: "x").squished?).to be(true)
      expect(chats.size).to eq(1)
      expect(checks).to eq(["Ada"])
    end

    it "does not shadow a call squish! answered" do
      reports = []
      klass = Class.new do
        include Squishling

        squishling model: "test-model", apprentice_mode: { report: ->(**report) { reports << report } }
        purpose "Parse the record."
        output_schema { string :name }
        squish_validate(both_paths: true)
        def call(record:) = record == "own" ? { name: "Ada" } : { name: squish!.name }
      end
      stub_llm({ "name" => "Ada" }, { "name" => "Ada" })

      expect(klass.call(record: "own").name).to eq("Ada") # control: the hardened path is shadowed
      expect(reports.size).to eq(1)

      expect(klass.call(record: "x").name).to eq("Ada")
      expect(reports.size).to eq(1)
    end

    it "judges what the method returns after a squish! that raised and it rescued" do
      stub_llm("not json")
      klass = reshaping { |_, _| { name: "own" } }
      klass.define_method(:call) do |record:|
        squish!
      rescue Squishling::InvalidOutputError
        { name: record }
      end

      expect { klass.call(record: "lower") }.to raise_error(Squishling::InvalidOutputError, /Deterministic/)
      expect(klass.call(record: "Upper").name).to eq("Upper")
    end

    it "judges nothing after a squish! the squish_fallback answered, whatever the method returns" do
      stub_llm("not json")
      klass = reshaping { |_, _| { name: "lower" } }
      klass.squish_fallback { |_error, **| { name: "fallback" } }

      expect(klass.call(record: "x").name).to eq("lower")
    end

    it "does not judge again an answer a parent returned untouched through super" do
      checks = []
      stub_llm({ "name" => "Ada" })
      parent = reshaping(checks:) { |answer, _| answer }
      child = Class.new(parent) { def call(**) = super }

      expect(child.call(record: "x").name).to eq("Ada")
      expect(checks).to eq(["Ada"])
    end

    it "forgets an earlier squish!'s answer when a later one raises, so a changed return is judged" do
      stub_llm("not json", "not json")
      fallbacks = 0
      klass = Class.new do
        include Squishling

        purpose "Parse the record."
        output_schema { string :name }
        squish_validate(both_paths: true) { |result, **| "must be capitalized" unless result.name.match?(/\A[A-Z]/) }
        squish_fallback do |_error, **|
          (fallbacks += 1) == 1 ? { name: "Fallback" } : raise(IOError, "fallback down")
        end

        def call(*)
          squish! # answered by the fallback
          begin
            squish!
          rescue IOError
            nil
          end
          { name: "lower" }
        end
      end

      expect { klass.call(record: "x") }.to raise_error(Squishling::InvalidOutputError, /Deterministic/)
      expect(fallbacks).to eq(2)
    end

    describe "with a non-object root schema, whose answers are bare values" do
      let(:checks) { [] }
      let(:tagger) do
        seen = checks
        Class.new do
          include Squishling

          squish(:names, purpose: "Name them.") { array(of: :string) }
          squish_validate(both_paths: true) do |names, **|
            seen << names
            "too many" if names.size > 2
          end

          def names(trim:) = trim ? squish!.first(1) : squish!
        end
      end

      it "does not judge again an answer squish! returned untouched" do
        stub_llm(%w[a b])

        expect(tagger.new.names(trim: false)).to eq(%w[a b])
        expect(checks).to eq([%w[a b]])
      end

      it "judges a return the method reshaped" do
        stub_llm(%w[a b])

        expect(tagger.new.names(trim: true)).to eq(%w[a])
        expect(checks).to eq([%w[a b], %w[a]])
      end

      it "judges a return of its own that the rules reject" do
        stub_llm(%w[a b])
        tagger.define_method(:names) { |**| squish! && %w[x y z] }

        expect { tagger.new.names(trim: false) }.to raise_error(Squishling::InvalidOutputError, /Deterministic/)
      end

      it "judges nothing after the fallback answered, even for a bare value" do
        stub_llm("not json")
        klass = Class.new(tagger) { squish_fallback { |_error, **| %w[a b c] } }
        klass.define_method(:names) { |**| squish! && %w[x y z] }

        expect(klass.new.names(trim: false)).to eq(%w[x y z])
      end
    end

    it "judges a return reshaped through a parent that called squish!" do
      stub_llm({ "name" => "Ada" })
      parent = reshaping { |answer, _| { name: answer.name.downcase } }
      child = Class.new(parent) { def call(**) = super }

      expect { child.call(record: "x") }.to raise_error(Squishling::InvalidOutputError, /Deterministic/)
    end
  end

  describe "through a parent implementation (super)" do
    let(:base) do
      parser do
        squish_validate(both_paths: true)
        def call(*) = { nope: 1 }
      end
    end

    it "hands off the draft a parent returns that the schema rejects" do
      chats = stub_llm({ "name" => "Ada" })
      child = Class.new(base) { def call(*) = super }

      result = child.call(record: "Ada")

      expect(result.squished?).to be(true)
      expect(payload_of(chats.first)["hardened_failure_result"]).to eq("nope" => 1)
    end

    it "raises it when both_paths is off" do
      chats = stub_llm
      base.squish_validate(both_paths: false)
      child = Class.new(base) { def call(*) = super }

      expect { child.call(record: "Ada") }.to raise_error(Squishling::InvalidOutputError, /Deterministic/)
      expect(chats).to be_empty
    end

    it "does not hand off when the child swallows the parent's rejection and returns something valid" do
      chats = stub_llm
      child = Class.new(base) do
        def call(*)
          super
        rescue Squishling::InvalidOutputError
          { name: "recovered" }
        end
      end

      expect(child.call(record: "Ada").squished?).to be(false)
      expect(chats).to be_empty
    end
  end

  describe "a field's validate: rule" do
    def capitalized
      Class.new do
        include Squishling

        purpose "Parse the record."
        output_schema { string :name, validate: ->(value, **) { "must be capitalized" unless value.match?(/\A[A-Z]/) } }

        def call(record:) = { name: record }
      end
    end

    it "is held against the hardened return under both_paths, like the LLM's" do
      chats = stub_llm({ "name" => "Ada" })
      klass = capitalized
      klass.squish_validate(both_paths: true)

      result = klass.call(record: "ada")

      expect(result.name).to eq("Ada")
      expect(result.squished?).to be(true)
      expect(payload_of(chats.first)["hardened_failure_messages"]).to eq(["name: must be capitalized"])
    end

    it "does not run on the hardened return by default" do
      chats = stub_llm

      expect(capitalized.call(record: "ada").name).to eq("ada")
      expect(chats).to be_empty
    end
  end

  describe "under an experiment" do
    let(:klass) do
      Class.new do
        include Squishling

        squishling model: "sonnet"
        purpose "Parse the record."
        output_schema { string :name }
        squish_validate(both_paths: true)
        squish_experiment(:streaming) do
          hypothesis "The streaming parser is faster", lowers: :latency
          window ends_at: "2999-01-01"
          challenger traffic_percent: 50, implementation: :alt
        end

        def self.to_s = "Parser"
        def call(record:) = { name: record }
        def alt(record:) = { nope: record }
      end
    end

    it "hands a challenger implementation's rejected return to the LLM, without reverting" do
      chats = stub_llm({ "name" => "Ada" })

      result = Squishling::Experiment.forcing(klass, :streaming, :challenger) { klass.call(record: "Ada") }

      expect(result.name).to eq("Ada")
      expect(result.squished?).to be(true)
      expect(chats.size).to eq(1)
      expect(payload_of(chats.first)["hardened_failure_result"]).to eq("nope" => "Ada")
    end

    it "lets the champion's own Ruby answer when the challenger's return is fine" do
      chats = stub_llm
      klass.define_method(:alt) { |record:| { name: record.upcase } }

      result = Squishling::Experiment.forcing(klass, :streaming, :challenger) { klass.call(record: "ada") }

      expect(result.name).to eq("ADA")
      expect(chats).to be_empty
    end
  end

  describe "with apprentice mode" do
    let(:reports) { [] }
    let(:klass) do
      hook = ->(**report) { reports << report }
      Class.new do
        include Squishling

        squishling model: "test-model", apprentice_mode: { report: hook }
        purpose "Parse the record."
        output_schema { string :name }
        squish_validate(both_paths: true)

        def self.to_s = "Parser"
        def call(record:) = record.include?(",") ? { name: "Ada" } : { nope: record }
      end
    end

    it "shadows a hardened return that was accepted" do
      stub_llm({ "name" => "Ada" })

      result = klass.call(record: "Ada,1815")

      expect(result.squished?).to be(false)
      expect(reports.size).to eq(1)
      expect(reports.first[:match]).to be(true)
    end

    it "does not shadow a call the LLM answered because Ruby's return was rejected" do
      stub_llm({ "name" => "Ada" })

      result = klass.call(record: "Ada")

      expect(result.squished?).to be(true)
      expect(reports).to be_empty
    end
  end
end
