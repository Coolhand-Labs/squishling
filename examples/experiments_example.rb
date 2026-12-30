# frozen_string_literal: true

# Live tests: squish_experiment (champion/challenger tests) against a small provider model.
# Run: bundle exec ruby examples/experiments_example.rb [--provider openai|anthropic] [--api-key KEY] [--model MODEL]
# Key: --api-key, else OPENAI_API_KEY (ANTHROPIC_API_KEY for --provider anthropic), else exits 1.
#
# Every arm makes real requests, so each scenario shows what an app's outer-loop agent would be told: the arm each
# request is tagged with, the exposure of each call (with its real token counts), and the end of a window. The
# assertions read only what Squishling reports, never the model's wording, so a model that answers validly passes.

require_relative "support/live_harness"
require "squishling/testing" # for with_challenger / with_champion only; it installs nothing by itself

module ExperimentsExample
  POSITIVE = "Absolutely love it: fast shipping, great quality, works perfectly."
  # A review with no clear sentiment, so a challenger that narrows the enum has to choose.
  FLAT = "It arrived on Tuesday. It is a phone case. It is blue."

  # Error a challenger's implementation raises, named in its revert_on:.
  class LocalParseError < StandardError; end

  class << self
    attr_reader :recorder, :squawked

    # A fresh recorder and squawk capture around each scenario's calls.
    def recording
      @recorder = LiveHarness::ExposureRecorder.new
      @squawked = []
      reports = @squawked
      Squishling.configure do |config|
        config.outer_loop_agent = recorder
        config.squawk = ->(output:, metadata:, error:) { reports << { output:, metadata:, error: } }
      end
      yield
    ensure
      Squishling.configure do |config|
        config.outer_loop_agent = nil
        config.squawk = nil
      end
    end

    # A named squished class, so labels and experiment keys read "ExperimentsExample::Name#call". The block declares
    # its experiment (and anything else it needs).
    def define(name, &)
      klass = Class.new do
        include Squishling

        squishling model: LiveHarness.model, provider: Squishling.config.default_provider
        purpose "Classify the sentiment of the review."
        output_schema { string :sentiment, enum: %w[positive negative neutral] }
      end
      const_set(name, klass)
      klass.class_eval(&)
      klass
    end

    # The checks every exposure of a call the model answered must pass.
    def check_answered(exposure)
      facts = exposure.facts
      LiveHarness.check(facts.squished, "#{exposure.arm}: expected squished, got #{facts.to_h}")
      LiveHarness.check(facts.tokens[:input].positive? && facts.tokens[:output].positive?,
        "#{exposure.arm}: expected real token counts, got #{facts.tokens}")
      LiveHarness.check(facts.latency_ms.positive?, "#{exposure.arm}: latency_ms was #{facts.latency_ms}")
      LiveHarness.check(exposure.request_ids.include?(exposure.accepted_request_id),
        "#{exposure.arm}: accepted #{exposure.accepted_request_id.inspect}, made #{exposure.request_ids}")
    end
  end
end

ExperimentsExample::SCENARIOS = [
  LiveHarness::Scenario.new("split_by keeps each unit on one arm, and both arms return the same result class", lambda do
    klass = ExperimentsExample.define("Reviews") do
      squish_experiment :careful do
        hypothesis "Asking for care doesn't change a clear answer", holds: :feedback
        window ends_at: "2999-01-01"
        split_by :reviewer
        challenger traffic_percent: 50, append_to_purpose: "Read the whole review before you answer."
      end
    end
    ExperimentsExample.recording do
      # Assignment is a fixed hash of the experiment and the unit: call each reviewer until both arms have served.
      results = {}
      "a".upto("l") do |reviewer|
        result = klass.call(review: ExperimentsExample::POSITIVE, reviewer:)
        results[ExperimentsExample.recorder.exposures.last.arm] ||= [reviewer, result]
        break if results.size == 2
      end
      LiveHarness.check(results.size == 2, "only #{results.keys} served 12 reviewers")
      champion, challenger = results.values_at(:champion, :challenger).map(&:last)
      LiveHarness.check(champion.instance_of?(challenger.class), "#{champion.class} vs #{challenger.class}")

      # The same reviewer lands on the same arm again.
      reviewer = results[:challenger].first
      klass.call(review: ExperimentsExample::POSITIVE, reviewer:)
      again = ExperimentsExample.recorder.exposures.last
      LiveHarness.check(again.arm == :challenger, "#{reviewer} moved to #{again.arm}")

      exposures = ExperimentsExample.recorder.exposures
      exposures.each { |exposure| ExperimentsExample.check_answered(exposure) }
      calls = ExperimentsExample.recorder.calls
      LiveHarness.check(calls.map(&:experiment).uniq == ["ExperimentsExample::Reviews#call/careful"],
        "requests were tagged #{calls.map(&:experiment).uniq}")
      fingerprints = (exposures.map(&:fingerprint) + calls.map(&:fingerprint)).uniq
      LiveHarness.check(fingerprints.one?, "requests and exposures carried fingerprints #{fingerprints}")
      LiveHarness.check(calls.map(&:arm) == exposures.map(&:arm), "requests were tagged #{calls.map(&:arm)}, " \
                                                                  "exposures #{exposures.map(&:arm)}")
      LiveHarness.check(ExperimentsExample.squawked.all? { |report| report[:metadata][:arm] },
        "a squawk report had no arm")
      "#{ExperimentsExample.recorder.exposures.size} exposures, both arms"
    end
  end),
  LiveHarness::Scenario.new("a challenger's narrower enum is the one its answer is held to", lambda do
    klass = ExperimentsExample.define("Narrowed") do
      squish_experiment :no_neutral do
        hypothesis "Forcing a side doesn't hurt", holds: :feedback
        window ends_at: "2999-01-01"
        challenger traffic_percent: 50 do
          output_schema_override do
            string :sentiment, enum: %w[positive negative], description: "Pick the closer of the two; never neutral."
          end
        end
      end
    end
    ExperimentsExample.recording do
      champion = Squishling::Testing.with_champion(klass, :no_neutral) { klass.call(review: ExperimentsExample::FLAT) }
      challenger = Squishling::Testing.with_challenger(klass, :no_neutral) do
        klass.call(review: ExperimentsExample::FLAT)
      end
      LiveHarness.check(%w[positive negative].include?(challenger.sentiment),
        "the challenger answered #{challenger.sentiment.inspect}, outside its enum")
      LiveHarness.check(champion.instance_of?(challenger.class), "#{champion.class} vs #{challenger.class}")
      exposures = ExperimentsExample.recorder.exposures
      LiveHarness.check(exposures.map(&:arm) == %i[champion challenger], "exposures were #{exposures.map(&:arm)}")
      exposures.each { |exposure| ExperimentsExample.check_answered(exposure) }
      "champion #{champion.sentiment}, challenger #{challenger.sentiment}"
    end
  end),
  LiveHarness::Scenario.new("a squishsum challenger's two samples are counted on its exposure", lambda do
    klass = ExperimentsExample.define("Sampled") do
      squish_experiment :second_opinion do
        hypothesis "Two samples cut misclassifications", lowers: :corrections, holds: :cost
        window ends_at: "2999-01-01"
        challenger traffic_percent: 50,
          harness: { type: :squishsum, compare: ->(first, second, **) { first.sentiment == second.sentiment } }
      end
    end
    ExperimentsExample.recording do
      Squishling::Testing.with_challenger(klass, :second_opinion) { klass.call(review: ExperimentsExample::POSITIVE) }
      exposure = LiveHarness.sole(ExperimentsExample.recorder.exposures, "exposure")
      ExperimentsExample.check_answered(exposure)
      LiveHarness.check(exposure.facts.attempts == 2 && exposure.request_ids.size == 2,
        "expected 2 requests, got #{exposure.request_ids}")
      roles = ExperimentsExample.recorder.calls.map(&:role)
      LiveHarness.check(roles == %i[sample sample], "requests were #{roles}")
      "2 samples, #{exposure.facts.tokens[:input] + exposure.facts.tokens[:output]} tokens"
    end
  end),
  LiveHarness::Scenario.new("squish: true sends the model a call the champion answers on the hardened path", lambda do
    klass = ExperimentsExample.define("Rerouted") do
      define_method(:call) { |review:| { sentiment: review.include?("love") ? "positive" : "neutral" } }
      squish_experiment :let_the_model_read do
        hypothesis "The model reads reviews as well as the keyword rule", holds: :feedback
        window ends_at: "2999-01-01"
        challenger traffic_percent: 50, squish: true
      end
    end
    ExperimentsExample.recording do
      ruby = Squishling::Testing.with_champion(klass, :let_the_model_read) do
        klass.call(review: ExperimentsExample::POSITIVE)
      end
      model = Squishling::Testing.with_challenger(klass, :let_the_model_read) do
        klass.call(review: ExperimentsExample::POSITIVE)
      end
      LiveHarness.check(!ruby.squished? && model.squished?, "squished? was #{ruby.squished?} / #{model.squished?}")
      LiveHarness.check(ruby.instance_of?(model.class), "#{ruby.class} vs #{model.class}")
      by_arm = ExperimentsExample.recorder.exposures.to_h { |exposure| [exposure.arm, exposure] }
      LiveHarness.check(!by_arm.fetch(:champion).facts.squished && by_arm[:champion].request_ids.empty?,
        "the champion's exposure was #{by_arm[:champion].facts.to_h}")
      ExperimentsExample.check_answered(by_arm.fetch(:challenger))
      "Ruby #{ruby.sentiment}, model #{model.sentiment}"
    end
  end),
  LiveHarness::Scenario.new("a failing challenger reverts to the champion, which asks the model", lambda do
    klass = ExperimentsExample.define("Reverting") do
      define_method(:call) { |**| squish! }
      define_method(:parse_locally) { |review:| raise ExperimentsExample::LocalParseError, "can't read: #{review.size}" }
      squish_experiment :local_parser do
        hypothesis "A local parser is faster", lowers: :latency
        window ends_at: "2999-01-01"
        challenger traffic_percent: 50, implementation: :parse_locally,
          revert_on: [ExperimentsExample::LocalParseError]
      end
    end
    ExperimentsExample.recording do
      result = Squishling::Testing.with_challenger(klass, :local_parser) do
        klass.call(review: ExperimentsExample::POSITIVE)
      end
      LiveHarness.check(result.squished? && result.sentiment == "positive", "the champion answered #{result.to_h}")
      exposure = LiveHarness.sole(ExperimentsExample.recorder.exposures, "exposure")
      facts = exposure.facts
      LiveHarness.check(exposure.arm == :challenger && facts.reverted,
        "the exposure was #{exposure.arm} #{facts.to_h}")
      LiveHarness.check(facts.error == ExperimentsExample::LocalParseError.name, "error was #{facts.error}")
      # A developer's own error leaves the process as its class alone, never the message.
      LiveHarness.check(facts.error_message == ExperimentsExample::LocalParseError.name,
        "error_message was #{facts.error_message}")
      ExperimentsExample.check_answered(exposure)
      rescued = LiveHarness.sole(ExperimentsExample.squawked, "squawk report")[:metadata]
      LiveHarness.check(rescued[:arm] == :champion && rescued[:rescued],
        "squawk said #{rescued.slice(:arm, :rescued)}")
      "reverted, champion #{result.sentiment}"
    end
  end),
  LiveHarness::Scenario.new("the kill switch and a closed window send every call to the champion, unreported", lambda do
    open = ExperimentsExample.define("Switched") do
      squish_experiment :always_challenge do
        hypothesis "Brief answers are as good", lowers: :cost, holds: :feedback
        window ends_at: "2999-01-01"
        challenger traffic_percent: 99.99, append_to_purpose: "Be brief."
      end
    end
    closed = ExperimentsExample.define("Ended") do
      squish_experiment :finished do
        hypothesis "Brief answers are as good", lowers: :cost, holds: :feedback
        window starts_at: "2000-01-01", ends_at: "2000-02-01", squawk_on_end: true
        challenger traffic_percent: 99.99, append_to_purpose: "Be brief."
      end
    end
    ExperimentsExample.recording do
      Squishling.config.experiments_enabled = false
      open.call(review: ExperimentsExample::POSITIVE)
      Squishling.config.experiments_enabled = true
      2.times { closed.call(review: ExperimentsExample::POSITIVE) }

      recorder = ExperimentsExample.recorder
      LiveHarness.check(recorder.exposures.empty?, "expected no exposures, got #{recorder.exposures.size}")
      LiveHarness.check(recorder.calls.size == 3, "expected 3 requests, got #{recorder.calls.size}")
      LiveHarness.check(recorder.calls.all? { |call| call.arm.nil? }, "a request was tagged with an arm")
      ending = LiveHarness.sole(recorder.endings, "window end")
      LiveHarness.check(ending.experiment == "ExperimentsExample::Ended#call/finished", "ended #{ending.experiment}")
      notices = ExperimentsExample.squawked.select { |report| report[:metadata][:experiment_ended] }
      LiveHarness.check(notices.size == 1 && notices.first[:output].nil?, "expected one squawk_on_end report")
      "3 calls on the champion, one end notice"
    ensure
      Squishling.config.experiments_enabled = true
    end
  end)
].freeze

provider, settings = LiveHarness.provider_option(File.basename(__FILE__))
LiveHarness.run(script: File.basename(__FILE__), provider: provider.to_sym, scenarios: ExperimentsExample::SCENARIOS,
  **settings)
