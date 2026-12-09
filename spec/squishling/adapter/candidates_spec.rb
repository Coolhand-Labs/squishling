# frozen_string_literal: true

require "spec_helper"
require "squishling/testing"

RSpec.describe Squishling::Adapter::Candidates do
  def named_adapter(&body)
    Class.new(Squishling::Adapter::Base) do
      class_eval(&body) if body

      def initialize(**)
        super()
      end

      def complete(_request)
        Squishling::Adapter::Response.new(content: '{"label":"ok"}')
      end
    end
  end

  let(:config) { Squishling.config }
  let(:unavailable) { named_adapter { def available? = false } }
  let(:available) { named_adapter }

  # spec_helper clears SQUISHLING_ADAPTER around every example.
  after { Squishling.reset_adapters! }

  describe "Adapter::Base#available?" do
    it "is true unless an adapter says otherwise" do
      expect(Squishling::Adapter::Base.new.available?).to be(true)
    end
  end

  describe "a list of candidates" do
    it "uses the first usable entry" do
      Squishling.register_adapter(:first_choice, available)
      Squishling.register_adapter(:second_choice, available)
      config.adapter = %i[first_choice second_choice]

      expect(config.resolved_adapter).to be_a(available)
      expect(config.resolved_adapter).to be_an_instance_of(Squishling::Adapter::Registry.fetch(:first_choice))
    end

    it "takes the same forms as a single adapter, options and instances included" do
      mine = available.new
      Squishling.register_adapter(:with_option, Class.new(available) do
        def initialize(flag: false)
          super() && (@flag = flag)
        end
      end)
      config.adapter = [{ type: :with_option, flag: true }, mine]

      expect(config.resolved_adapter).to be_an_instance_of(Squishling::Adapter::Registry.fetch(:with_option))
      config.adapter = [unavailable.new, mine]
      expect(config.resolved_adapter).to equal(mine)
    end

    it "skips an entry that isn't registered, because its gem isn't in the bundle" do
      config.adapter = [{ type: :apple_fm, ignore_unsupported_params: true }, :ruby_llm]

      expect(config.resolved_adapter).to be_a(Squishling::Adapters::RubyLLM)
    end

    it "skips an entry whose gem is missing" do
      allow(Squishling::Adapters::RubyLLM).to receive(:new).and_raise(Squishling::Adapters::RubyLLM::MissingGemError,
        "x")
      Squishling.register_adapter(:local_one, available)
      config.adapter = %i[ruby_llm local_one]

      expect(config.resolved_adapter).to be_a(available)
    end

    it "skips an entry that reports it can't run here" do
      Squishling.register_adapter(:only_on_a_mac, unavailable)
      Squishling.register_adapter(:everywhere, available)
      config.adapter = %i[only_on_a_mac everywhere]

      expect(config.resolved_adapter).to be_an_instance_of(Squishling::Adapter::Registry.fetch(:everywhere))
    end

    it "asks again each time, so an adapter that becomes available is used" do
      state = { ready: false }
      Squishling.register_adapter(:flaky, named_adapter { define_method(:available?) { state[:ready] } })
      Squishling.register_adapter(:steady, available)
      config.adapter = %i[flaky steady]

      expect(config.resolved_adapter).to be_an_instance_of(Squishling::Adapter::Registry.fetch(:steady))
      state[:ready] = true
      expect(config.resolved_adapter).to be_an_instance_of(Squishling::Adapter::Registry.fetch(:flaky))
    end

    it "uses an entry that is registered after the list was assigned" do
      config.adapter = [{ type: :late_arrival, flag: true }, :ruby_llm]
      expect(config.resolved_adapter).to be_a(Squishling::Adapters::RubyLLM)

      late = Class.new(available) { def initialize(flag: false) = super() && (@flag = flag) }
      Squishling.register_adapter(:late_arrival, late)

      expect(config.resolved_adapter).to be_an_instance_of(late)
      expect(config.resolved_adapter).to equal(config.resolved_adapter)
    end

    it "fails a late entry's bad option when it is first needed" do
      config.adapter = [{ type: :late_arrival, bogus: true }, :ruby_llm]
      Squishling.register_adapter(:late_arrival, Class.new(available) { def initialize(flag: false) = super() && flag })

      expect { config.resolved_adapter }.to raise_error(Squishling::ConfigurationError, /bogus/)
    end

    it "lets any adapter say its gem is missing with Adapter::MissingGemError" do
      Squishling.register_adapter(:needs_gem, Class.new(available) do
        def initialize = raise(Squishling::Adapter::MissingGemError, "needs a gem")
      end)
      config.adapter = %i[needs_gem ruby_llm]

      expect(config.resolved_adapter).to be_a(Squishling::Adapters::RubyLLM)
    end

    it "skips a late entry whose gem turns out to be missing" do
      config.adapter = [{ type: :late_arrival }, :ruby_llm]
      Squishling.register_adapter(:late_arrival, Class.new(available) do
        def initialize = raise(Squishling::Adapter::MissingGemError, "needs a gem")
      end)

      expect(config.resolved_adapter).to be_a(Squishling::Adapters::RubyLLM)
    end

    it "names a late entry whose gem is missing as such when none is usable" do
      config.adapter = [{ type: :late_arrival }]
      Squishling.register_adapter(:late_arrival, Class.new(available) do
        def initialize = raise(Squishling::Adapter::MissingGemError, "needs a gem")
      end)

      expect { config.resolved_adapter }.to raise_error(Squishling::ConfigurationError, /:late_arrival \(its gem isn't/)
    end

    it "reuses the auto-detected adapter when SQUISHLING_ADAPTER names its type" do
      detected = config.resolved_adapter
      ENV["SQUISHLING_ADAPTER"] = "ruby_llm"

      expect(config.resolved_adapter).to equal(detected)
    end

    it "takes a Hash entry with String keys" do
      Squishling.register_adapter(:with_option, Class.new(available) { def initialize(flag: false) = super() && flag })
      config.adapter = [{ "type" => "with_option", "flag" => true }]

      expect(config.resolved_adapter).to be_an_instance_of(Squishling::Adapter::Registry.fetch(:with_option))
    end

    it "lets an available? that raises propagate, unwrapped" do
      Squishling.register_adapter(:broken, named_adapter { def available? = raise(IOError, "boom") })
      config.adapter = %i[broken ruby_llm]

      expect { config.resolved_adapter }.to raise_error(IOError, "boom")
    end

    it "builds a registered entry when assigned, so a bad option fails at setup" do
      Squishling.register_adapter(:strict_one, Class.new(available) { def initialize(needed:) = super() && needed })

      expect do
        config.adapter = %i[strict_one ruby_llm]
      end.to raise_error(Squishling::ConfigurationError, /needs needed/)
      expect do
        config.adapter = [{ type: :ruby_llm, bogus: 1 }]
      end.to raise_error(Squishling::ConfigurationError, /bogus/)
    end

    it "rejects an empty list, and an entry that is not an adapter" do
      expect { config.adapter = [] }.to raise_error(Squishling::ConfigurationError, /can't be empty/)
      expect { config.adapter = [:ruby_llm, 42] }.to raise_error(Squishling::ConfigurationError, /entry 1/)
      expect { config.adapter = [{ flag: 1 }] }.to raise_error(Squishling::ConfigurationError, /needs a type:/)
    end

    it "raises a ConfigurationError naming each skipped candidate when none is usable" do
      Squishling.register_adapter(:only_on_a_mac, unavailable)
      allow(Squishling::Adapters::RubyLLM).to receive(:new).and_raise(Squishling::Adapters::RubyLLM::MissingGemError,
        "x")
      config.adapter = [{ type: :apple_fm }, :only_on_a_mac, :ruby_llm]

      expect { config.resolved_adapter }.to raise_error(Squishling::ConfigurationError) do |error|
        expect(error.message).to include(":apple_fm (not registered", ":only_on_a_mac (it reports it can't run here",
          ":ruby_llm (its gem isn't available")
      end
    end

    it "fails the first call, not setup, when none is usable" do
      Squishling.register_adapter(:only_on_a_mac, unavailable)
      config.adapter = [:only_on_a_mac]
      klass = Class.new do
        include Squishling

        squishling model: "m"
        purpose "p"
        output_schema { string :label }
      end

      expect { klass.call(text: "x") }.to raise_error(Squishling::ConfigurationError, /no usable adapter/)
    end

    it "never puts an adapter's own state into a message or inspect" do
      secret = Class.new(available) { def initialize(api_key: nil) = super() && (@api_key = api_key) }
      Squishling.register_adapter(:keyed, secret)
      config.adapter = [{ type: :keyed, api_key: "sk-LIVEKEY" }, :nope]

      expect(config.adapter.inspect).not_to include("sk-LIVEKEY")
      config.adapter = [{ type: :not_there_yet, api_key: "sk-LIVEKEY" }]
      expect(config.adapter.inspect).not_to include("sk-LIVEKEY")
      expect(YAML.dump(config.adapter.instance_variable_get(:@entries))).not_to include("sk-LIVEKEY")
      expect { Marshal.dump(config.adapter.instance_variable_get(:@entries)) }.to raise_error(TypeError)
      expect { config.adapter = [{ type: :keyed, api_key: "sk-LIVEKEY", extra: 1 }] }
        .to raise_error(Squishling::ConfigurationError) { |error| expect(error.message).not_to include("sk-LIVEKEY") }
    end

    it "is restored by assigning back what the reader returned" do
      Squishling.register_adapter(:everywhere, available)
      config.adapter = %i[everywhere]
      candidates = config.adapter
      config.adapter = nil
      config.adapter = candidates

      expect(config.resolved_adapter).to be_a(available)
    end

    it "resolves to the same adapter from many threads" do
      Squishling.register_adapter(:everywhere, available)
      config.adapter = %i[nope everywhere]

      found = Array.new(8) { Thread.new { Array.new(50) { config.resolved_adapter } } }.flat_map(&:value)

      expect(found.uniq(&:object_id).size).to eq(1)
      expect(found.first).to be_an_instance_of(Squishling::Adapter::Registry.fetch(:everywhere))
    end

    it "builds a late-registered entry once, whatever threads race for it" do
      config.adapter = [{ type: :late_arrival }, :ruby_llm]
      Squishling.register_adapter(:late_arrival, available)
      start = Queue.new

      found = Array.new(8) do
        Thread.new do
          start.pop
          Array.new(50) { config.resolved_adapter }
        end
      end
      8.times { start << :go }

      expect(found.flat_map(&:value).uniq(&:object_id).size).to eq(1)
    end

    it "does not auto-detect RubyLLM when the list has none usable" do
      expect(Squishling::Adapter).not_to receive(:detect)
      config.adapter = [{ type: :apple_fm }]

      expect { config.resolved_adapter }.to raise_error(Squishling::ConfigurationError)
    end
  end

  describe "SQUISHLING_ADAPTER" do
    it "changes nothing when unset or blank" do
      Squishling.register_adapter(:other, available)
      config.adapter = :ruby_llm
      ENV["SQUISHLING_ADAPTER"] = "  "

      expect(config.resolved_adapter).to be_a(Squishling::Adapters::RubyLLM)
    end

    it "prefers a registered adapter over config.adapter, a candidate list, and detection" do
      Squishling.register_adapter(:other, available)
      ENV["SQUISHLING_ADAPTER"] = "other"
      config.adapter = :ruby_llm
      expect(config.resolved_adapter).to be_a(available)

      config.adapter = %i[ruby_llm]
      expect(config.resolved_adapter).to be_a(available)

      config.adapter = nil
      expect(config.resolved_adapter).to be_a(available)
    end

    it "lets a developer opt out of a candidate that would be chosen" do
      Squishling.register_adapter(:dev_only, available)
      config.adapter = %i[dev_only ruby_llm]
      expect(config.resolved_adapter).to be_a(available)

      ENV["SQUISHLING_ADAPTER"] = "ruby_llm"
      expect(config.resolved_adapter).to be_a(Squishling::Adapters::RubyLLM)
    end

    it "is read at resolution time, so it can change between calls" do
      Squishling.register_adapter(:other, available)
      config.adapter = :ruby_llm

      expect(config.resolved_adapter).to be_a(Squishling::Adapters::RubyLLM)
      ENV["SQUISHLING_ADAPTER"] = "other"
      expect(config.resolved_adapter).to be_a(available)
      ENV.delete("SQUISHLING_ADAPTER")
      expect(config.resolved_adapter).to be_a(Squishling::Adapters::RubyLLM)
    end

    it "uses a name from config.adapters, with its options" do
      mine = available.new
      config.adapters = { mine: mine }
      config.adapter = :ruby_llm
      ENV["SQUISHLING_ADAPTER"] = "mine"

      expect(config.resolved_adapter).to equal(mine)
    end

    it "uses a candidate of that name with its options, even one that reports it can't run here" do
      Squishling.register_adapter(:only_on_a_mac, unavailable)
      config.adapter = %i[only_on_a_mac ruby_llm]
      ENV["SQUISHLING_ADAPTER"] = "only_on_a_mac"

      expect(config.resolved_adapter).to be_an_instance_of(unavailable)
    end

    it "builds a registered adapter once, and again when the registration changes" do
      Squishling.register_adapter(:other, available)
      ENV["SQUISHLING_ADAPTER"] = "other"
      first = config.resolved_adapter

      expect(config.resolved_adapter).to equal(first)
      Squishling.reset_adapters!
      Squishling.register_adapter(:other, named_adapter)
      expect(config.resolved_adapter).not_to equal(first)
    end

    it "is a ConfigurationError for an unknown name, naming what is available" do
      config.adapters = { mine: available.new }
      config.adapter = [{ type: :apple_fm }, :ruby_llm]
      ENV["SQUISHLING_ADAPTER"] = "bogus"

      expect { config.resolved_adapter }.to raise_error(Squishling::ConfigurationError,
        /isn't registered or configured \(registered: :ruby_llm.*configured: :mine, :apple_fm, :ruby_llm/)
    end

    it "never repeats the value, whatever it looks like" do
      %w[sk-LIVEKEY-1234 bogus deadbeefdeadbeefdeadbeefdeadbeef].each do |value|
        ENV["SQUISHLING_ADAPTER"] = value

        expect { config.resolved_adapter }.to raise_error(Squishling::ConfigurationError) do |error|
          expect(error.message).not_to include(value)
          expect(error.message).to include("SQUISHLING_ADAPTER")
        end
      end
    end

    it "ignores surrounding whitespace in the name" do
      Squishling.register_adapter(:other, available)
      ENV["SQUISHLING_ADAPTER"] = " other\n"

      expect(config.resolved_adapter).to be_a(available)
    end

    it "uses the configured adapter itself when it is of the named class, with its options" do
      mine = Squishling::Adapters::OpenAICompatible.new(base_url: "http://localhost:11434/v1")
      config.adapter = mine
      ENV["SQUISHLING_ADAPTER"] = "openai_compatible"

      expect(config.resolved_adapter).to equal(mine)
    end

    describe "naming a registered type that is configured under another name or class" do
      let(:local) { Squishling::Adapters::OpenAICompatible.new(base_url: "http://localhost:11434/v1") }
      let(:other_local) { Squishling::Adapters::OpenAICompatible.new(base_url: "http://localhost:8080/v1") }
      let(:subclass) { Class.new(Squishling::Adapters::OpenAICompatible) }

      before { ENV["SQUISHLING_ADAPTER"] = "openai_compatible" }

      it "uses the config.adapters entry of that class, whatever its name, with its options" do
        config.adapters = { local: { type: :openai_compatible, base_url: "http://localhost:11434/v1" } }

        expect(config.resolved_adapter).to equal(config.adapters[:local])
        expect(config.adapter_for(nil)).to equal(config.adapters[:local])
      end

      it "uses a config.adapter instance of a subclass of that class, with its options" do
        mine = subclass.new(base_url: "http://localhost:11434/v1")
        config.adapter = mine

        expect(config.resolved_adapter).to equal(mine)
      end

      it "uses a candidate entry of that class registered under another name" do
        Squishling.register_adapter(:local_llm, Squishling::Adapters::OpenAICompatible)
        config.adapter = [{ type: :local_llm, base_url: "http://localhost:11434/v1" }, :ruby_llm]

        expect(config.resolved_adapter).to equal(config.adapter.named(:local_llm))
        expect(config.resolved_adapter.inspect).to include("localhost:11434")
      end

      it "prefers an exact class over a subclass when both are configured" do
        config.adapters = { exact: local, sub: subclass.new(base_url: "http://localhost:9/v1") }

        expect(config.resolved_adapter).to equal(local)
      end

      it "counts one adapter configured twice only once" do
        config.adapters = { local: local }
        config.adapter = local

        expect(config.resolved_adapter).to equal(local)
      end

      it "is a ConfigurationError naming the configured names when more than one is of that class" do
        config.adapters = { local: local, other: other_local }
        config.adapter = :ruby_llm

        expect { config.resolved_adapter }.to raise_error(Squishling::ConfigurationError) do |error|
          expect(error.message).to include("SQUISHLING_ADAPTER", ":openai_compatible", ":local", ":other")
          expect(error.message).not_to match(/localhost|11434|8080|api_key/)
          expect { config.adapter_for(nil) }.to raise_error(Squishling::ConfigurationError, /:local/)
        end
      end

      it "lets a single config.adapter of exactly that class win over config.adapters entries of it" do
        config.adapters = { local: local }
        config.adapter = other_local

        expect(config.resolved_adapter).to equal(other_local)
      end

      it "is ambiguous across config.adapters and a candidate entry, naming both" do
        config.adapters = { local: local }
        config.adapter = [other_local, :ruby_llm]

        expect { config.resolved_adapter }.to raise_error(Squishling::ConfigurationError,
          /config\.adapters\[:local\].*config\.adapter's entry 0/)
      end

      it "prefers an exact candidate over a subclass in config.adapters" do
        config.adapters = { sub: subclass.new(base_url: "http://localhost:9/v1") }
        config.adapter = [local, :ruby_llm]

        expect(config.resolved_adapter).to equal(local)
      end

      it "is ambiguous among subclass instances when none is of exactly that class" do
        config.adapters = { one: subclass.new(base_url: "http://localhost:1/v1"),
                            two: subclass.new(base_url: "http://localhost:2/v1") }

        expect { config.resolved_adapter }.to raise_error(Squishling::ConfigurationError, /:one.*:two/)
      end

      it "takes a late-registered candidate of a subclass of that class" do
        config.adapter = [{ type: :late_sub, base_url: "http://localhost:11434/v1" }, :ruby_llm]
        Squishling.register_adapter(:late_sub, subclass)

        expect(config.resolved_adapter).to equal(config.adapter.named(:late_sub))
      end

      it "ignores a candidate of that class whose gem is missing" do
        config.adapter = [{ type: :gemless }, local]
        Squishling.register_adapter(:gemless, Class.new(Squishling::Adapters::OpenAICompatible) do
          def initialize(**) = raise(Squishling::Adapter::MissingGemError, "needs a gem")
        end)

        expect(config.resolved_adapter).to equal(local)
      end

      it "is satisfied by naming one of them, which then wins" do
        config.adapters = { local: local, other: other_local }
        ENV["SQUISHLING_ADAPTER"] = "other"

        expect(config.resolved_adapter).to equal(other_local)
      end

      it "reports the ambiguity from Squishling.verify, once, naming where, without a request" do
        calls = []
        probe = named_adapter { define_method(:complete) { |_request| calls << :complete } }
        Squishling.register_adapter(:probe, probe)
        ENV["SQUISHLING_ADAPTER"] = "probe"
        config.adapters = { one: probe.new, two: probe.new }

        Squishling::ClassRegistry.reset!
        messages = Squishling.verify.problems.map(&:message)

        expect(messages).to contain_exactly(a_string_matching(/SQUISHLING_ADAPTER.*:one.*:two/))
        expect(calls).to be_empty
      end

      it "tells two candidate instances of that class apart by position" do
        config.adapter = [local, other_local]

        expect { config.resolved_adapter }.to raise_error(Squishling::ConfigurationError,
          /config\.adapter's entry 0 \(an instance of .*config\.adapter's entry 1 \(an instance of/)
      end

      it "ignores a candidate that was skipped, and one that is of another class" do
        config.adapter = [{ type: :apple_fm }, available.new, local]

        expect(config.resolved_adapter).to equal(local)
      end

      it "picks up a candidate registered after the list was assigned" do
        config.adapter = [{ type: :late_local, base_url: "http://localhost:11434/v1" }, :ruby_llm]
        Squishling.register_adapter(:late_local, Squishling::Adapters::OpenAICompatible)

        expect(config.resolved_adapter.inspect).to include("localhost:11434")
        expect(config.resolved_adapter).to equal(config.adapter.named(:late_local))
      end

      it "doesn't build a late candidate of another class, so its bad options aren't raised" do
        config.adapter = [{ type: :late_bad }, :ruby_llm]
        Squishling.register_adapter(:late_bad, Class.new(available) do
          def initialize(**) = raise(Squishling::ConfigurationError, "bad options")
        end)

        expect(config.resolved_adapter.inspect).to include("api.openai.com")
      end

      it "doesn't count the auto-detected adapter as configured, whatever has been resolved before" do
        config.adapters = { only: :ruby_llm }
        ENV["SQUISHLING_ADAPTER"] = "ruby_llm"
        before_detection = config.resolved_adapter
        ENV.delete("SQUISHLING_ADAPTER")
        config.resolved_adapter # detects RubyLLM
        ENV["SQUISHLING_ADAPTER"] = "ruby_llm"

        expect(before_detection).to equal(config.adapters[:only])
        expect(config.resolved_adapter).to equal(config.adapters[:only])
      end

      it "still builds the registered adapter bare when nothing configured is of that class" do
        config.adapters = { mine: available.new }
        config.adapter = :ruby_llm

        built = config.resolved_adapter
        expect(built).to be_an_instance_of(Squishling::Adapters::OpenAICompatible)
        expect(built.inspect).to include("api.openai.com")
        expect(config.resolved_adapter).to equal(built)
      end

      it "doesn't win over the adapter an escalation step names" do
        config.adapters = { local: local, other: other_local }

        expect(config.adapter_for(:other)).to equal(other_local)
      end

      it "doesn't win over Squishling::Testing's adapter_override, ambiguous or not" do
        config.adapters = { local: local, other: other_local }
        fake = FakeAdapter.new
        config.adapter_override = fake

        expect(config.adapter_for(nil)).to equal(fake)
      end
    end

    it "doesn't win over the adapter an escalation step names" do
      named = unavailable.new
      config.adapters = { local: named }
      config.adapter = :ruby_llm
      Squishling.register_adapter(:other, available)
      ENV["SQUISHLING_ADAPTER"] = "other"

      expect(config.adapter_for(:local)).to equal(named)
      expect(config.adapter_for(nil)).to be_a(available)
      expect(config.adapter_for(nil)).not_to equal(named)
    end

    it "resolves from many threads" do
      Squishling.register_adapter(:other, available)
      ENV["SQUISHLING_ADAPTER"] = "other"

      found = Array.new(8) { Thread.new { Array.new(50) { config.resolved_adapter } } }.flat_map(&:value)

      expect(found.uniq(&:object_id).size).to eq(1)
    end
  end

  describe "Squishling::Testing" do
    it "still answers for every step, over a candidate list and the variable" do
      Squishling.register_adapter(:other, available)
      config.adapter = %i[other ruby_llm]
      ENV["SQUISHLING_ADAPTER"] = "other"
      guard = Squishling::Testing::ForbiddenAdapter.new
      config.adapter = config.adapter_override = guard

      expect(config.adapter_for(nil)).to equal(guard)
      expect(config.adapter_for(:anything)).to equal(guard)
    end

    it "wins even when only the override is set and the variable names an adapter" do
      Squishling.register_adapter(:other, available)
      ENV["SQUISHLING_ADAPTER"] = "other"
      fake = FakeAdapter.new
      config.adapter_override = fake

      expect(config.adapter_for(nil)).to equal(fake)
    end

    it "keeps a candidate list through no_llm_call" do
      Squishling.register_adapter(:everywhere, available)
      config.adapter = %i[everywhere]
      candidates = config.adapter

      Squishling::Testing.no_llm_call { nil }

      expect(config.adapter).to equal(candidates)
    end
  end

  describe "Squishling.verify" do
    before { Squishling::ClassRegistry.reset! }

    def messages
      Squishling.verify.problems.map(&:to_s)
    end

    it "is clean when a candidate is usable, and when others are skipped" do
      Squishling.register_adapter(:everywhere, available)
      config.adapter = [{ type: :apple_fm }, :everywhere]

      expect(Squishling.verify).to be_ok
    end

    it "reports a list with no usable candidate, naming each" do
      Squishling.register_adapter(:only_on_a_mac, unavailable)
      config.adapter = [{ type: :apple_fm }, :only_on_a_mac]

      expect(messages).to contain_exactly(
        a_string_matching(/\Aadapter: config\.adapter has no usable adapter; skipped :apple_fm.*:only_on_a_mac/)
      )
    end

    it "reports an unknown SQUISHLING_ADAPTER, even when config.adapters names others" do
      config.adapters = { mine: available.new }
      ENV["SQUISHLING_ADAPTER"] = "bogus"

      expect(messages).to contain_exactly(a_string_matching(/SQUISHLING_ADAPTER names an adapter that isn't/))
    end

    it "reports it once, not for each squished method" do
      config.adapter = FakeAdapter.new
      ENV["SQUISHLING_ADAPTER"] = "bogus"
      squishling_class do
        squishling model: "m", purpose: "p"
        squish(:one) { string :a }
        squish(:two) { string :b }
      end

      expect(messages.grep(/SQUISHLING_ADAPTER/).size).to eq(1)
    end

    it "checks the variable once, and a step's own named adapter still, when config.adapters is set" do
      config.adapters = { mine: FakeAdapter.new }
      ENV["SQUISHLING_ADAPTER"] = "bogus"
      squishling_class do
        squishling escalation: [{ model: "m", adapter: :mine }, { model: "n" }], purpose: "p"
        squish(:one) { string :a }
      end

      expect(messages.grep(/SQUISHLING_ADAPTER/).size).to eq(1)
      expect(messages.grep(/unknown adapter/)).to be_empty
    end

    it "reports a bad variable once, even with a judgment judge that needs the default adapter" do
      ENV["SQUISHLING_ADAPTER"] = "bogus"
      squishling_class do
        squishling model: "m", purpose: "p",
          harness: { type: :judged_squishsum, judge: { model: "j", type: :judgment } }
        squish(:one) { string :a }
      end

      expect(messages.grep(/SQUISHLING_ADAPTER/).size).to eq(1)
      expect(messages.grep(/judge needs/)).to be_empty
    end

    it "is clean when the variable names a usable adapter" do
      Squishling.register_adapter(:other, available)
      config.adapter = [{ type: :apple_fm }]
      ENV["SQUISHLING_ADAPTER"] = "other"

      expect(Squishling.verify).to be_ok
    end

    it "makes no request: it builds adapters and asks available?, nothing more" do
      calls = []
      probe = named_adapter do
        define_method(:available?) { (calls << :available?) && true }
        define_method(:complete) { |_r| calls << :complete }
        define_method(:judgments?) { true }
        define_method(:judge) { |*_a, **_o| calls << :judge }
      end
      Squishling.register_adapter(:probe, probe)
      config.adapter = %i[probe]
      squishling_class do
        squishling model: "m", purpose: "p",
          harness: { type: :judged_squishsum, judge: { model: "j", type: :judgment } }
        squish(:one) { string :a }
      end

      Squishling.verify

      expect(calls.uniq).to eq([:available?])
    end
  end
end
