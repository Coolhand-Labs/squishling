# frozen_string_literal: true

# Live tests: Squishling's Coolhand outer-loop agent against a small provider model and a real coolhand gem (0.9.0+).
# Run: bundle exec ruby examples/coolhand_example.rb [--provider openai|anthropic] [--api-key KEY] [--model MODEL]
# Key: --api-key, else OPENAI_API_KEY (ANTHROPIC_API_KEY for --provider anthropic), else exits 1.
#
# The provider requests are real, so the coolhand gem captures them as it would in your app. Its log requests go
# to a throwaway server on 127.0.0.1 instead of coolhandlabs.com, so nothing needs a Coolhand account, and each
# scenario can read back exactly what Coolhand was sent, `declared` identity included.

require_relative "support/live_harness"
require "socket"
require "squishling/testing" # for with_challenger only; it installs nothing by itself

begin
  require "coolhand"
rescue LoadError
  warn "coolhand_example.rb: the coolhand gem is missing. Add `gem \"coolhand\", \"~> 0.9\"` to your bundle."
  exit 1
end
unless Coolhand.respond_to?(:with_context)
  warn "coolhand_example.rb: coolhand #{Coolhand::VERSION} has no Coolhand.with_context; it needs 0.9.0 or newer."
  exit 1
end

module CoolhandExample
  # Stands in for coolhandlabs.com: records each POSTed llm_request_log, feedback, and experiment event, and answers
  # 201. Plain sockets, so it needs no gem.
  class Capture
    # The endpoints recorded, by path, with the key each one's JSON body wraps its record in (nil: the whole body).
    ENDPOINTS = {
      "/api/v2/llm_request_logs" => [:logs, "llm_request_log"],
      "/api/v2/llm_request_log_feedbacks" => [:feedbacks, "llm_request_log_feedback"],
      "/api/v2/experiment_events" => [:experiment_events, nil]
    }.freeze

    def initialize
      @server = TCPServer.new("127.0.0.1", 0)
      @records = Hash.new { |hash, kind| hash[kind] = [] }
      @lock = Mutex.new
      @thread = Thread.new { serve }
    end

    def base_url = "http://127.0.0.1:#{@server.addr[1]}/api"

    # What Coolhand has sent since the last #clear, as parsed Hashes: `llm_request_log`s, feedbacks, and the bodies of
    # experiment event batches.
    def logs = records(:logs)
    def feedbacks = records(:feedbacks)
    def experiment_events = records(:experiment_events)

    def clear = @lock.synchronize { @records.clear }

    def stop
      @thread.kill
      @server.close
    end

    private

    def serve
      loop { Thread.new(@server.accept) { |client| handle(client) } }
    rescue IOError, Errno::EBADF
      nil # the server was closed
    end

    def handle(client)
      verb, path = client.gets.to_s.split
      length = 0
      while (line = client.gets) && line != "\r\n"
        length = line.split(":", 2).last.to_i if line.downcase.start_with?("content-length:")
      end
      body = client.read(length).to_s
      endpoint = ENDPOINTS[path.to_s.split("?").first]
      record(body, *endpoint) if verb == "POST" && endpoint
      client.write("HTTP/1.1 201 Created\r\nContent-Type: application/json\r\nContent-Length: 2\r\n" \
                   "Connection: close\r\n\r\n{}")
    ensure
      client.close
    end

    def records(kind) = @lock.synchronize { @records[kind].dup }

    def record(body, kind, key)
      parsed = JSON.parse(body)
      entry = key ? parsed[key] : parsed
      @lock.synchronize { @records[kind] << entry } if entry
    rescue JSON::ParserError => e
      warn "coolhand_example.rb: Coolhand sent a body that isn't JSON (#{e.message})"
    end
  end

  REVIEW = "Absolutely love it — best purchase I've made all year!"

  class << self
    attr_reader :capture

    # Points Coolhand at the capture server, with synchronous logging so a log has arrived once the call returns,
    # and runs the scenarios inside it.
    def around
      @capture = Capture.new
      Coolhand.configure do |config|
        config.api_key = "example-key"
        config.base_url = capture.base_url
        config.silent = true
        config.async_logging = false
      end
      yield
    ensure
      capture&.stop
    end

    # A named subclass, so the workload key reads "CoolhandExample::Reviews#call" rather than an anonymous class.
    def define(name, **declaration)
      klass = Class.new(LiveHarness::SentimentClassifier)
      CoolhandExample.const_set(name, klass)
      klass.squishling(provider: Squishling.config.default_provider, **declaration)
      klass
    end

    def model = LiveHarness.model

    # What the installed coolhand gem takes, worked out here from the gem itself (not from the agent being tested):
    # experiment tags on logs (with_context's experiment_key:, arm:, fingerprint:) and experiment events
    # (Coolhand.experiment_service).
    def gem_takes_experiment_tags?
      keywords = Coolhand.method(:with_context).parameters.map(&:last)
      %i[experiment_key arm fingerprint].all? { |keyword| keywords.include?(keyword) }
    end

    def gem_has_experiment_service? = Coolhand.respond_to?(:experiment_service)

    # Waits up to timeout seconds for the block to hold (feedback is sent from a background worker), and returns
    # whether it did.
    def eventually(timeout: 20)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
      until yield
        return false if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

        sleep 0.1
      end
      true
    end

    # The `declared` identity of every request Coolhand captured since the last scenario.
    def declared
      Coolhand.flush
      capture.logs.filter_map { |log| log["declared"] }
    end

    def templates = declared.map { |identity| identity.dig("template", "key") }
  end
end

CoolhandExample::SCENARIOS = [
  LiveHarness::Scenario.new("a call is declared to Coolhand with no outer-loop agent configured", lambda do
    CoolhandExample.capture.clear
    CoolhandExample.define("Auto", model: CoolhandExample.model).call(review: CoolhandExample::REVIEW)

    identity = CoolhandExample.declared.first
    LiveHarness.check(identity, "Coolhand captured no declared identity")
    LiveHarness.check(identity["reporter"] == "squishling", "reporter was #{identity['reporter'].inspect}")
    LiveHarness.check(identity["workload"]["key"] == "CoolhandExample::Auto#call",
      "workload was #{identity['workload']}")
    LiveHarness.check(identity["workload"]["description"] == identity["workload"]["key"],
      "description was #{identity['workload']['description'].inspect}")
    LiveHarness.check(identity.dig("template", "key") == "CoolhandExample::Auto#call/squish:L1",
      "template was #{identity['template']}")
    identity.dig("template", "name")
  end),
  LiveHarness::Scenario.new("an escalation declares each level as its own template", lambda do
    CoolhandExample.capture.clear
    model = CoolhandExample.model
    klass = CoolhandExample.define("Escalating", escalation: [{ model:, params: { max_output_tokens: 4096 } },
                                                              { model:, params: { max_output_tokens: 8192 } }])
    # The first answer is always rejected, so the call escalates to the second level.
    seen = 0
    klass.squish_validate { |_result, **| "try again" if (seen += 1) == 1 }
    klass.call(review: CoolhandExample::REVIEW)

    expected = %w[CoolhandExample::Escalating#call/squish:L1 CoolhandExample::Escalating#call/squish:L2]
    LiveHarness.check(CoolhandExample.templates == expected, "templates were #{CoolhandExample.templates.inspect}")
    "L1, L2"
  end),
  LiveHarness::Scenario.new("squishsum declares each sample, from the worker threads that make the requests", lambda do
    CoolhandExample.capture.clear
    klass = CoolhandExample.define("Sampled", model: CoolhandExample.model,
      harness: { type: :squishsum, compare: ->(first, second, **) { first.sentiment == second.sentiment } })
    klass.call(review: CoolhandExample::REVIEW)

    templates = CoolhandExample.templates.sort
    expected = %w[CoolhandExample::Sampled#call/sample:a CoolhandExample::Sampled#call/sample:b]
    LiveHarness.check(templates == expected, "templates were #{templates.inspect}")
    "sample:a, sample:b"
  end),
  LiveHarness::Scenario.new("a judge is declared as its own template", lambda do
    CoolhandExample.capture.clear
    model = CoolhandExample.model
    provider = Squishling.config.default_provider
    # compare: never agrees, so the judge always runs.
    klass = CoolhandExample.define("Judged", model:,
      harness: { type: :judged_squishsum, compare: ->(*) { false }, judge: { model:, provider: } })
    klass.call(review: CoolhandExample::REVIEW)

    templates = CoolhandExample.templates.sort
    expected = %w[CoolhandExample::Judged#call/judge CoolhandExample::Judged#call/sample:a
                  CoolhandExample::Judged#call/sample:b]
    LiveHarness.check(templates == expected, "templates were #{templates.inspect}")
    "sample:a, sample:b, judge"
  end),
  LiveHarness::Scenario.new("outer_loop_agent = false stops declaring, and Coolhand still captures the call", lambda do
    CoolhandExample.capture.clear
    Squishling.configure { |config| config.outer_loop_agent = false }
    CoolhandExample.define("Silenced", model: CoolhandExample.model).call(review: CoolhandExample::REVIEW)
    Coolhand.flush

    logs = CoolhandExample.capture.logs
    LiveHarness.check(logs.size == 1, "expected the one captured request, got #{logs.size}")
    LiveHarness.check(logs.first["declared"].nil?, "expected no declared identity, got #{logs.first['declared']}")
  ensure
    Squishling.configure { |config| config.outer_loop_agent = nil }
  end),
  LiveHarness::Scenario.new("a custom outer-loop agent gets the request's usage, and replaces Coolhand's", lambda do
    CoolhandExample.capture.clear
    usages = []
    agent = Object.new
    agent.define_singleton_method(:around) { |_call, &block| usages << block.call }
    Squishling.configure { |config| config.outer_loop_agent = agent }
    CoolhandExample.define("Metered", model: CoolhandExample.model).call(review: CoolhandExample::REVIEW)

    usage = usages.first
    LiveHarness.check(usages.size == 1, "expected 1 usage, got #{usages.size}")
    LiveHarness.check(usage.input_tokens.to_i.positive? && usage.output_tokens.to_i.positive?,
      "usage was #{usage.inspect}")
    LiveHarness.check(usage.model.is_a?(String), "model was #{usage.model.inspect}")
    LiveHarness.check(CoolhandExample.capture.logs.size == 1, "expected the one captured request")
    LiveHarness.check(CoolhandExample.declared.empty?, "Coolhand declarations should come from its own agent only")
    "in=#{usage.input_tokens} out=#{usage.output_tokens} #{usage.model}"
  ensure
    Squishling.configure { |config| config.outer_loop_agent = nil }
  end),
  LiveHarness::Scenario.new("a challenger's request reaches Coolhand with its id, tagged if the gem can", lambda do
    CoolhandExample.capture.clear
    klass = CoolhandExample.define("Experimented", model: CoolhandExample.model)
    klass.squish_experiment(:careful) do
      hypothesis "Asking for care doesn't change a clear answer", holds: :feedback
      window ends_at: "2999-01-01"
      challenger traffic_percent: 50, append_to_purpose: "Read the whole review before you answer."
    end
    call_id = Squishling.with_call_id("example-#{Process.pid}") do |handle|
      Squishling::Testing.with_challenger(klass, :careful) do
        klass.call(review: CoolhandExample::REVIEW)
      end
      handle.call_id
    end
    Coolhand.flush

    log = LiveHarness.sole(CoolhandExample.capture.logs, "captured request")
    LiveHarness.check(log["client_unique_id"] == "#{call_id}.1", "client_unique_id was #{log['client_unique_id']}")
    LiveHarness.check(log.dig("declared", "template", "key") == "CoolhandExample::Experimented#call/squish:L1",
      "declared #{log['declared']}")
    tag = log.dig("declared", "experiment")
    if CoolhandExample.gem_takes_experiment_tags?
      LiveHarness.check(tag.is_a?(Hash) && tag.slice("key", "arm") ==
        { "key" => "CoolhandExample::Experimented#call/careful", "arm" => "challenger" }, "the tag was #{tag.inspect}")
      LiveHarness.check(tag["fingerprint"].to_s.match?(/\A\h{12}\z/), "the fingerprint was #{tag['fingerprint']}")
      next "tagged #{tag['arm']}"
    end

    LiveHarness.check(tag.nil?, "a gem without experiment tags sent #{tag.inspect}")
    "coolhand #{Coolhand::VERSION} takes no experiment tags: request id only"
  end),
  LiveHarness::Scenario.new("a challenger that reverts sends Coolhand its loss as agent feedback", lambda do
    CoolhandExample.capture.clear
    klass = CoolhandExample.define("Reverting", model: CoolhandExample.model)
    # The challenger's rule rejects every answer, so it runs out of attempts and the champion answers the call.
    klass.squish_experiment(:picky) do
      hypothesis "A stricter rule is fine", holds: :failures
      window ends_at: "2999-01-01"
      challenger traffic_percent: 50 do
        output_schema_override do
          string :sentiment, enum: %w[positive negative neutral], validate: ->(_value, **) { "not this time" }
        end
      end
    end
    result = Squishling::Testing.with_challenger(klass, :picky) { klass.call(review: CoolhandExample::REVIEW) }
    LiveHarness.check(result.sentiment == "positive", "the champion answered #{result.to_h}")
    loss_of = ->(feedback) { feedback["creator_unique_id"] == "squishling-experiment" }
    arrived = CoolhandExample.eventually { CoolhandExample.capture.feedbacks.any?(&loss_of) }
    Coolhand.flush

    feedbacks = CoolhandExample.capture.feedbacks
    loss = feedbacks.find(&loss_of)
    LiveHarness.check(arrived && loss, "no loss feedback reached Coolhand (got #{feedbacks.size} feedbacks)")
    LiveHarness.check(loss["sentiment"] == "dislike" && loss["creator_type"] == "agent", "the loss was #{loss}")
    LiveHarness.check(loss["explanation"].include?("the challenger failed (Squishling::InvalidOutputError)"),
      "the explanation was #{loss['explanation']}")
    logged = CoolhandExample.capture.logs.map { |log| log["client_unique_id"] }
    LiveHarness.check(logged.include?(loss["client_unique_id"]), "the loss names #{loss['client_unique_id']}, " \
                                                                 "not one of the logged requests #{logged}")
    if CoolhandExample.gem_has_experiment_service?
      LiveHarness.check(CoolhandExample.eventually { CoolhandExample.capture.experiment_events.any? },
        "Coolhand.experiment_service sent no experiment events")
    else
      events = CoolhandExample.capture.experiment_events
      LiveHarness.check(events.empty?, "a gem without experiment_service sent #{events.size} event batches")
    end
    "dislike on #{loss['client_unique_id']}, #{logged.size} logged requests"
  end),
  LiveHarness::Scenario.new("raise_errors: true checks, when assigned, what the installed gem can do", lambda do
    # Coolhand is configured (around) and has feedback_service and client ids (0.12+), so only the experiment features
    # can be missing.
    missing = []
    missing << "experiment tags on logs" unless CoolhandExample.gem_takes_experiment_tags?
    missing << "experiment events" unless CoolhandExample.gem_has_experiment_service?
    begin
      Squishling.configure { |config| config.outer_loop_agent = { type: :coolhand, raise_errors: true } }
    rescue Squishling::ConfigurationError => e
      LiveHarness.check(missing.any?, "it raised though the gem has the experiment features: #{e.message}")
      LiveHarness.check(missing.all? { |feature| e.message.include?(feature) }, "the message was #{e.message}")
      next "coolhand #{Coolhand::VERSION} refused, missing #{missing.join(' and ')}"
    end

    LiveHarness.check(missing.empty?, "it didn't raise though the gem lacks #{missing.join(' and ')}")
    "coolhand #{Coolhand::VERSION} has every feature Squishling sends"
  ensure
    Squishling.configure { |config| config.outer_loop_agent = nil }
  end)
].freeze

provider, settings = LiveHarness.provider_option(File.basename(__FILE__))
LiveHarness.run(
  script: File.basename(__FILE__),
  provider: provider.to_sym,
  scenarios: CoolhandExample::SCENARIOS,
  around: ->(&scenarios) { CoolhandExample.around(&scenarios) },
  **settings
)
