# frozen_string_literal: true

# Shared harness for the live examples: resolves the provider API key, configures an adapter (RubyLLM's by
# default) and Squishling for one small model, and runs a set of scenarios that exercise the gem end to end.

require "optparse"
require "tempfile"
require "zlib"
require "bundler/setup"
require "squishling"

module LiveHarness
  Scenario = Struct.new(:name, :block)

  module_function

  # Key resolution order: --api-key flag, then the provider's env var, else exit 1.
  # params: generation params the model supports, applied to every scenario.
  # rejected_params: params the model is known to reject, which must fail loudly (used by the shared scenarios).
  # scenarios: the Scenarios to run (the shared ones by default). around: a callable that runs the block it is
  # given inside whatever a script needs set up and torn down for its scenarios (a local server, say).
  # adapter: :ruby_llm (the default; the key is given to RubyLLM) or a callable that takes the API key and returns a
  # value for config.adapter.
  def run(script:, provider:, env_var:, default_model:, params:, rejected_params: {}, scenarios: SCENARIOS, around: nil,
    adapter: :ruby_llm)
    options = parse_options(script, default_model)
    api_key = options[:api_key] || ENV.fetch(env_var, nil)
    if api_key.nil? || api_key.strip.empty?
      warn "#{script}: no API key. Pass --api-key KEY or set #{env_var}."
      exit 1
    end

    Squishling.configure do |config|
      config.adapter = configure_adapter(adapter, provider, api_key)
      config.default_escalation = [{ model: options[:model], attempts: 2 }]
      config.default_provider = provider
      config.default_params = params
      # squish_validate (and the schema) also hold the hardened path's return, so both paths meet the same rules: a Ruby
      # return they reject is handed to the LLM, with the draft and the problems, instead of being returned.
      config.validate_both_paths = true
      # The LLM is told why the hardened path failed it, ahead of the input: what the path returned and what was wrong
      # with it, or which guard kept the call from it. On by default (a class turns it off with
      # `squish_failure_context false`); these are its default limits on how much of it is sent.
      config.failure_context = true
      config.failure_context_max_result_chars = 4_000
      config.failure_context_max_messages = 20
      # A reply wrapped in a markdown code fence (```json ... ```) is invalid output, retried or escalated like any
      # other: a strict-schema model replies with the JSON alone. true accepts exactly that one wrapper, for a model or
      # server with no native structured output, and can be declared per class (`squishling code_fence: true`), per
      # method (`squish :name, code_fence: true`) or per escalation step (`{ model: "local-llama", code_fence: true }`).
      # false is the default, so every scenario below runs strict unless its class says otherwise.
      config.default_code_fence = false
    end
    @rejected_params = rejected_params
    @ruby_llm = adapter == :ruby_llm
    @model = options[:model]

    puts "Squishling live examples: #{provider} / #{options[:model]} / params #{params.inspect}\n\n"
    count_failures = -> { scenarios.count { |scenario| !run_scenario(scenario) } }
    failures = around ? around.call(&count_failures) : count_failures.call
    puts "\n#{scenarios.size - failures}/#{scenarios.size} passed"
    exit(failures.zero? ? 0 : 1)
  end

  # The providers a script can pick with --provider (see .provider_option), each with its key's env var, default model,
  # and the generation params that model supports.
  PROVIDERS = {
    "openai" => { env_var: "OPENAI_API_KEY", default_model: "gpt-6-luna", params: { thinking: { effort: :low } } },
    "anthropic" => { env_var: "ANTHROPIC_API_KEY", default_model: "claude-haiku-4-5-20251001",
                     params: { temperature: 0 } }
  }.freeze

  # The provider a script was run with (--provider NAME or --provider=NAME, "openai" by default), taken out of ARGV
  # so .run's option parser doesn't refuse it, with its PROVIDERS settings: [name, settings].
  def provider_option(script)
    inline = ARGV.index { |arg| arg.start_with?("--provider=") }
    name = if inline
      ARGV.delete_at(inline).delete_prefix("--provider=")
    elsif (index = ARGV.index("--provider"))
      ARGV.slice!(index, 2).last
    end
    name ||= "openai"
    abort("#{script}: --provider must be #{PROVIDERS.keys.join(' or ')}") unless PROVIDERS.key?(name)
    [name, PROVIDERS.fetch(name)]
  end

  def configure_adapter(adapter, provider, api_key)
    return adapter.call(api_key) unless adapter == :ruby_llm

    require "ruby_llm"
    RubyLLM.configure { |config| config.public_send(:"#{provider}_api_key=", api_key) }
    :ruby_llm
  end

  def parse_options(script, default_model)
    options = { model: default_model }
    OptionParser.new do |opts|
      opts.banner = "Usage: bundle exec ruby examples/#{script} [--api-key KEY] [--model MODEL]"
      opts.on("--api-key KEY", "Provider API key (overrides the env var)") { |key| options[:api_key] = key }
      opts.on("--model MODEL", "Model to test (default: #{default_model})") { |model| options[:model] = model }
    end.parse!
    options
  end

  def run_scenario(scenario)
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    detail = scenario.block.call
    puts "  ✓ #{scenario.name} (#{elapsed(started)}s)#{" — #{detail}" if detail.is_a?(String)}"
    true
  rescue StandardError => e
    puts "  ✗ #{scenario.name} (#{elapsed(started)}s)\n      #{e.class}: #{e.message}"
    false
  end

  def elapsed(started)
    (Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).round(2)
  end

  def rejected_params = @rejected_params

  # The model the run tests (--model, or the script's default).
  def model = @model

  # Whether the run goes through the RubyLLM adapter, the one that acts on cache: (and refuses a cache_control param).
  def ruby_llm? = @ruby_llm

  def check(condition, message)
    raise message unless condition
  end

  # The one item of list, checked to hold exactly one.
  def sole(list, what)
    check(list.size == 1, "expected one #{what}, got #{list.size}")
    list.first
  end

  # Routes "hardened" vendors to Ruby and everything else to the LLM.
  class InvoiceParser
    include Squishling

    purpose "Extract the invoice number, line items and total from the vendor's raw invoice text."
    output_schema do
      string :invoice_number
      number :total
      array :line_items do
        object do
          string :description
          integer :quantity
          number :unit_price
        end
      end
    end
    squish_when { |vendor:, **| vendor != "acme" }

    def call(vendor:, text:)
      result(invoice_number: "#{vendor.upcase}-#{text}", total: 0, line_items: [])
    end
  end

  # Unimplemented method with per-method purpose/schema and opt-in instance context.
  class TicketTriager
    include Squishling

    squish_context :customer_tier
    squish :triage, purpose: "Triage the support ticket. Enterprise customers with outages are high priority." do
      string :priority, enum: %w[low medium high]
      string :team, enum: %w[billing platform support]
    end

    def initialize(customer_tier:, api_client: Object.new)
      @customer_tier = customer_tier
      @api_client = api_client
    end

    def triage(ticket_text) = raise(NotImplementedError)
  end

  # Raw JSON Schema hash, strict-compliant.
  class SentimentClassifier
    include Squishling

    purpose "Classify the sentiment of the review."
    output_schema(
      type: "object",
      properties: {
        sentiment: { type: "string", enum: %w[positive negative neutral] },
        confidence: { type: "number" }
      },
      required: %w[sentiment confidence],
      additionalProperties: false
    )
  end

  # `optional` fields: null means "not mentioned", [] means "explicitly none".
  class VisitSummarizer
    include Squishling

    purpose <<~TEXT
      Summarize the clinic note. Use null for anything the note doesn't mention, and an empty list when
      the note explicitly says there are none.
    TEXT
    output_schema do
      array :symptoms, of: :string
      optional :vitals do
        object do
          integer :heart_rate
        end
      end
      optional :medications do
        array of: :string
      end
      optional :allergies do
        array of: :string
      end
    end
  end

  # Ruby parses "Name <email>"; anything else is handed to the LLM from the rescue, with the parse error as
  # context and this class's own source appended to the purpose.
  class ContactParser
    include Squishling

    purpose "Extract the contact's name and email address."
    append_to_purpose "The Ruby parser for well-formed contacts, for context on the expected output:", self
    output_schema do
      string :name
      string :email
    end

    def call(text:)
      match = text.match(/\A(?<name>[^<]+?)\s*<(?<email>[^>]+)>\z/)
      raise ArgumentError, "expected \"Name <email>\", got #{text.inspect}" unless match

      result(name: match[:name], email: match[:email])
    rescue ArgumentError => e
      squish!(
        append_to_purpose: "The Ruby parser failed on this input; the error is in the context.",
        context: { parse_error: e }
      )
    end
  end

  # Nothing to rescue by hand: the hardened path's draft is capitalized wrongly for squish_validate (held to it by
  # config.validate_both_paths), so the LLM is told the draft and the problems and corrects it. squish_rescue names an
  # error that hands off too (the error is in the context as `error`).
  class CapitalizedName
    include Squishling

    purpose "Return the person's name, properly capitalized."
    append_to_purpose "The code that drafted the name:", self
    squish_rescue ArgumentError, append_to_purpose: "An empty text has no name; reply with the name \"Unknown\"."
    output_schema { string :name }
    squish_validate do |result, **|
      "the name must start with a capital letter" unless result.name.match?(/\A[[:upper:]]/)
    end

    def call(text:)
      raise ArgumentError, "no name in the text" if text.strip.empty?

      { name: text.strip }
    end
  end

  # Images: two images in one call, so the answer depends on each reaching the model, in order.
  class ColorReader
    include Squishling

    purpose "Name the single dominant colour of each attached image: front_color for `front`, back_color for `back`."
    output_schema do
      string :front_color, enum: %w[red green blue]
      string :back_color, enum: %w[red green blue]
    end
  end

  # A solid-colour PNG, built in memory (large enough that the provider's vision model reads it reliably).
  def solid_png(red, green, blue, size = 256)
    chunk = ->(type, data) { [data.bytesize].pack("N") + type + data + [Zlib.crc32(type + data)].pack("N") }
    rows = Array.new(size) { "\x00".b + ([red, green, blue].pack("C3") * size) }.join
    "\x89PNG\r\n\x1A\n".b + chunk.call("IHDR", [size, size, 8, 2, 0, 0, 0].pack("NNCCCCC")) +
      chunk.call("IDAT", Zlib::Deflate.deflate(rows)) + chunk.call("IEND", "")
  end

  # Files passed as they are (no Squishling::Image wrapper): a PNG read from a Pathname, and a PDF from a Tempfile.
  class FileColorReader
    include Squishling

    purpose "Name the single dominant colour of the attached image."
    output_schema { string :color, enum: %w[red green blue] }
  end

  class PdfReader
    include Squishling

    purpose "Read the attached PDF and return its invoice number and total due, in cents."
    output_schema do
      string :invoice_number
      integer :total_cents
    end
  end

  # A one-page PDF with a line of Helvetica text per entry, built in memory so the example needs no fixture.
  def text_pdf(lines)
    shown = lines.map { |line| "(#{line}) Tj T*" }.join(" ")
    stream = "BT /F1 18 Tf 72 720 Td 24 TL #{shown} ET"
    bodies = [
      "<< /Type /Catalog /Pages 2 0 R >>",
      "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
      "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 4 0 R /Resources << /Font << /F1 5 0 R >> >> >>",
      "<< /Length #{stream.bytesize} >>\nstream\n#{stream}\nendstream",
      "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>"
    ]
    pdf = +"%PDF-1.4\n"
    offsets = bodies.each_with_index.map do |body, index|
      pdf.bytesize.tap { pdf << "#{index + 1} 0 obj\n#{body}\nendobj\n" }
    end
    xref = pdf.bytesize
    pdf << "xref\n0 #{bodies.size + 1}\n0000000000 65535 f \n"
    offsets.each { |offset| pdf << format("%010d 00000 n \n", offset) }
    pdf << "trailer\n<< /Size #{bodies.size + 1} /Root 1 0 R >>\nstartxref\n#{xref}\n%%EOF\n"
    pdf.b
  end

  # An experiment: the challenger adds a sentence to the purpose for half the reviewers.
  class ExperimentedSentiment
    include Squishling

    purpose "Classify the sentiment of the review."
    output_schema { string :sentiment, enum: %w[positive negative neutral] }

    squish_experiment :careful do
      hypothesis "Asking for care doesn't change a clear answer", holds: :feedback
      window ends_at: "2999-01-01"
      split_by :reviewer
      challenger traffic_percent: 50, append_to_purpose: "Read the whole review before you answer."
    end
  end

  # Records experiment exposures, passing each request on to the outer-loop agent the script set up (if any).
  # Records what Squishling tells an outer-loop agent about experiments: each request's Call, each exposure, and each
  # window's end. Thread-safe, since samples make their requests on worker threads.
  class ExposureRecorder
    def initialize(previous = nil)
      @previous = previous.respond_to?(:around) ? previous : nil
      @records = { calls: [], exposures: [], endings: [] }
      @lock = Mutex.new
    end

    def calls = read(:calls)
    def exposures = read(:exposures)
    def endings = read(:endings)

    def around(call, &)
      add(:calls, call)
      @previous ? @previous.around(call, &) : yield
    end

    def experiment(exposure) = add(:exposures, exposure)
    def experiment_ended(ending) = add(:endings, ending)

    private

    def read(kind) = @lock.synchronize { @records[kind].dup }
    def add(kind, record) = @lock.synchronize { @records[kind] << record }
  end

  # Fallback that must never run for a setup mistake.
  class Echo
    include Squishling

    purpose "Reply with one word."
    output_schema { string :word }
    squish_fallback { |_error, **| { word: "fallback" } }
  end

  # Accepts a model that wraps its reply in a markdown code fence, as a local model with no native structured output
  # may: `code_fence: true` on the class lets that one wrapper through (text around it is still invalid output).
  class FencedEcho
    include Squishling

    squishling code_fence: true
    purpose "Reply with one word."
    output_schema { string :word }
  end

  # A conditional rule (`given`): reason is nullable, but required when the review is rejected. The rule is
  # kept out of the provider's strict schema and enforced locally.
  class ReviewModerator
    include Squishling

    purpose "Moderate the product review. Reject spam or abuse and give a short reason; otherwise approve " \
            "it with a null reason."
    output_schema do
      string :status, enum: %w[approved rejected]
      optional(:reason) { string }
      given(status: "rejected") { string :reason, min_length: 1 }
    end
  end

  # squish_validate rejects the first answer, so the call escalates to a second step (same model, different
  # params, so a fresh chat that is shown the rejected output and the reason).
  class CheckedEcho
    include Squishling

    purpose "Reply with one lowercase word that names a color."
    output_schema { string :word }
    squish_validate do |result, **|
      @checks = (@checks || 0) + 1
      "pick a different color than #{result.word.inspect}" if @checks == 1
    end
    attr_reader :checks

    def self.escalate_on(model)
      Class.new(self) do
        # A provider pairs with the models declared at its own level, so the configured one is passed along.
        squishling provider: Squishling.config.default_provider,
          escalation: [{ model:, params: { max_output_tokens: 4096 } }, { model:, params: { max_output_tokens: 8192 } }]
      end
    end
  end

  INVOICE_TEXT = <<~TEXT
    GLOBEX CORP — Invoice #INV-2041
    3 x Widget @ $10.00
    2 x Gadget @ $25.00
    TOTAL DUE: $80.00
  TEXT

  SCENARIOS = [
    # "cal" hashes to the champion and "ada" to the challenger: assignment is a fixed hash, the same in every run.
    Scenario.new("an experiment serves both arms the same result type, and reports each exposure", lambda do
      previous = Squishling.config.outer_loop_agent
      recorder = ExposureRecorder.new(previous)
      Squishling.config.outer_loop_agent = recorder
      review = "Absolutely love it: fast shipping, great quality, works perfectly."
      champion = ExperimentedSentiment.call(review:, reviewer: "cal")
      challenger = ExperimentedSentiment.call(review:, reviewer: "ada")
      check(champion.instance_of?(challenger.class), "#{champion.class} vs #{challenger.class}")
      check([champion, challenger].all? { |result| result.sentiment == "positive" },
        "sentiments were #{[champion, challenger].map(&:sentiment).inspect}")
      arms = recorder.exposures.map(&:arm)
      check(arms == %i[champion challenger], "exposures were #{arms.inspect}")
      check(recorder.exposures.all? { |exposure| exposure.facts.squished && exposure.request_ids.one? },
        "unexpected facts: #{recorder.exposures.map { |exposure| exposure.facts.to_h }.inspect}")
      "champion and challenger both positive"
    ensure
      Squishling.config.outer_loop_agent = previous
    end),
    Scenario.new("routing predicate sends unhardened input to the LLM", lambda {
      result = InvoiceParser.call(vendor: "globex", text: INVOICE_TEXT)
      check(result.squished?, "expected an LLM result")
      check(result.invoice_number.include?("2041"), "invoice_number was #{result.invoice_number.inspect}")
      check((result.total - 80).abs < 0.01, "total was #{result.total.inspect}")
      check(result.line_items.size == 2, "expected 2 line items, got #{result.line_items.size}")
      check(result.line_items.first.is_a?(Data), "line items should be typed Data objects")
      "#{result.invoice_number}, total #{result.total}"
    }),
    Scenario.new("routing predicate keeps a call on the hardened path", lambda {
      result = InvoiceParser.call(vendor: "acme", text: "7")
      check(!result.squished?, "expected the hardened path")
      check(result.invoice_number == "ACME-7", "invoice_number was #{result.invoice_number.inspect}")
    }),
    Scenario.new("both paths return the same result class", lambda {
      llm = InvoiceParser.call(vendor: "globex", text: INVOICE_TEXT)
      ruby = InvoiceParser.call(vendor: "acme", text: "7")
      check(llm.instance_of?(ruby.class), "#{llm.class} vs #{ruby.class}")
    }),
    Scenario.new("NotImplementedError falls back to the LLM with squish_context", lambda {
      result = TicketTriager.new(customer_tier: "enterprise").triage("Production API is completely down for all users!")
      check(result.priority == "high", "priority was #{result.priority.inspect}")
      check(result.team == "platform", "team was #{result.team.inspect}")
      "#{result.priority} / #{result.team}"
    }),
    Scenario.new("squish! keeps well-formed input on the hardened path", lambda {
      result = ContactParser.call(text: "Ada Lovelace <ada@example.com>")
      check(!result.squished?, "expected the hardened path")
      check(result.email == "ada@example.com", "email was #{result.email.inspect}")
    }),
    Scenario.new("squish! hands a failed Ruby parse to the LLM with the class source appended", lambda {
      result = ContactParser.call(text: "You can reach Ada Lovelace at ada (at) example (dot) com.")
      check(result.squished?, "expected an LLM result")
      check(result.email == "ada@example.com", "email was #{result.email.inspect}")
      check(result.name.include?("Lovelace"), "name was #{result.name.inspect}")
      "#{result.name} <#{result.email}>"
    }),
    Scenario.new("a hardened return squish_validate rejects is corrected by the LLM, told the draft", lambda {
      result = CapitalizedName.call(text: "ada lovelace")
      check(result.squished?, "expected an LLM result")
      check(result.name.match?(/\A[[:upper:]]/), "name was #{result.name.inspect}")
      "ada lovelace -> #{result.name}"
    }),
    Scenario.new("a hardened return squish_validate accepts stays in Ruby", lambda {
      result = CapitalizedName.call(text: "Ada Lovelace")
      check(!result.squished?, "expected the deterministic path")
      check(result.name == "Ada Lovelace", "name was #{result.name.inspect}")
    }),
    Scenario.new("an error the hardened path raises is handed to the LLM without a rescue in the class", lambda {
      result = CapitalizedName.call(text: "   ")
      check(result.squished?, "expected an LLM result")
      check(result.name.is_a?(String), "name was #{result.name.inspect}")
      "error handed off, name #{result.name.inspect}"
    }),
    Scenario.new("raw JSON Schema hash output", lambda {
      result = SentimentClassifier.call(review: "Absolutely love it — best purchase I've made all year!")
      check(result.sentiment == "positive", "sentiment was #{result.sentiment.inspect}")
      check(result.confidence.is_a?(Numeric), "confidence was #{result.confidence.inspect}")
      "#{result.sentiment} (#{result.confidence})"
    }),
    Scenario.new("optional fields keep null (not mentioned) distinct from [] (none)", lambda {
      result = VisitSummarizer.call(note: "Patient reports a cough and fever. Heart rate 88. Takes no medications.")
      check(result.symptoms.size >= 2, "symptoms were #{result.symptoms.inspect}")
      check(result.vitals.is_a?(Data) && result.vitals.heart_rate == 88, "vitals were #{result.vitals.inspect}")
      check(result.medications == [], "medications were #{result.medications.inspect}")
      check(result.allergies.nil?, "allergies were #{result.allergies.inspect}")
      "medications=[] allergies=nil"
    }),
    Scenario.new("conditional (given) rules pass strict mode and are enforced locally", lambda {
      result = ReviewModerator.call(review: "BUY CHEAP WATCHES!!! visit spam-watches.example now!!!")
      check(result.status == "rejected", "status was #{result.status.inspect}")
      check(result.reason.is_a?(String) && !result.reason.empty?, "reason was #{result.reason.inspect}")
      "rejected: #{result.reason}"
    }),
    Scenario.new("squish_validate rejection escalates to a fresh chat on the next step", lambda {
      instance = CheckedEcho.escalate_on(Squishling.config.default_model_path.first[:model]).new
      result = instance.call
      check(instance.checks == 2, "expected 2 validator runs, got #{instance.checks.inspect}")
      check(result.word.match?(/\A[a-z]+\z/), "word was #{result.word.inspect}")
      "second answer: #{result.word}"
    }),
    Scenario.new("squishsum accepts two agreeing samples and squawk reports each attempt", lambda {
      model = Squishling.config.default_model_path.first[:model]
      calls = []
      # compare: looks at the sentiment only, since the model's confidence number differs between samples.
      klass = Class.new(SentimentClassifier) do
        squishling provider: Squishling.config.default_provider, model:,
          harness: { type: :squishsum, compare: ->(first, second, **) { first.sentiment == second.sentiment } },
          squawk: ->(output:, metadata:, error:) { calls << { output:, metadata:, error: } }
      end
      result = klass.call(review: "Absolutely love it — best purchase I've made all year!")
      check(result.squished?, "expected an LLM result")
      check(result.sentiment == "positive", "sentiment was #{result.sentiment.inspect}")
      check(calls.size == 2, "expected 2 squawk calls (one per sample), got #{calls.size}")
      # output is what the adapter returned: the JSON String (or a Hash, for an adapter that parses it itself).
      check(calls.all? { |call| call[:error].nil? && [String, Hash].include?(call[:output].class) },
        "unexpected squawk calls: #{calls.map { |call| call.values_at(:error, :output).map(&:class) }.inspect}")
      metadata = calls.map { |call| call[:metadata].slice(:model, :usage) }
      check(metadata.all? { |item| item[:model].is_a?(String) && item[:usage].is_a?(Hash) },
        "squawk metadata lacked a model or usage: #{metadata.inspect}")
      "agreed on #{result.sentiment}, squawk usage #{calls.first[:metadata][:usage].inspect}"
    }),
    Scenario.new("judged_squishsum samples concurrently and a chat judge picks a candidate", lambda {
      model = Squishling.config.default_model_path.first[:model]
      # compare: never agrees, so the judge (the same model, one attempt) always runs.
      klass = Class.new(SentimentClassifier) do
        squishling provider: Squishling.config.default_provider, model:,
          harness: { type: :judged_squishsum, compare: ->(*) { false },
                     judge: { model:, provider: Squishling.config.default_provider } }
      end
      result = klass.call(review: "Absolutely love it — best purchase I've made all year!")
      check(result.squished?, "expected an LLM result")
      check(result.sentiment == "positive", "sentiment was #{result.sentiment.inspect}")
      "judge picked #{result.sentiment} (#{result.confidence})"
    }),
    Scenario.new("the model reads two images sent with the call, in order", lambda {
      red = Squishling::Image.new(data: solid_png(220, 20, 20))
      blue = Squishling::Image.new(data: solid_png(20, 20, 220))
      result = ColorReader.call(front: red, back: blue)
      check(result.front_color == "red", "front_color was #{result.front_color.inspect}")
      check(result.back_color == "blue", "back_color was #{result.back_color.inspect}")
      "front #{result.front_color}, back #{result.back_color}"
    }),
    Scenario.new("the model reads a PNG passed as a Pathname, with no Image wrapper", lambda {
      Tempfile.create(["swatch", ".png"], binmode: true) do |file|
        file.write(solid_png(20, 200, 20))
        file.flush
        result = FileColorReader.call(image: Pathname.new(file.path))
        check(result.color == "green", "color was #{result.color.inspect}")
        result.color
      end
    }),
    Scenario.new("the model reads a PDF passed as a Tempfile", lambda {
      Tempfile.create(["invoice", ".pdf"], binmode: true) do |file|
        file.write(text_pdf(["Invoice INV-2041", "Total due: $80.00"]))
        file.flush
        result = PdfReader.call(document: file)
        check(result.invoice_number.include?("2041"), "invoice_number was #{result.invoice_number.inspect}")
        check(result.total_cents == 8000, "total_cents was #{result.total_cents.inspect}")
        "#{result.invoice_number}, #{result.total_cents} cents"
      end
    }),
    Scenario.new("cache: :system (the default) and cache: true (the whole request) both answer", lambda {
      declared = [[:default, nil], %i[system system], [:request, true]]
      declared.each do |name, cache|
        klass = Class.new(Echo)
        klass.squishling(cache:) unless cache.nil?
        result = klass.call
        check(result.squished?, "#{name}: expected an LLM result, got #{result.to_h.inspect}")
      end
      "answered with the default, :system and true"
    }),
    Scenario.new("a cache_control param is refused by the RubyLLM adapter before any request", lambda {
      next "not applicable: this adapter has no cache: and passes params on" unless LiveHarness.ruby_llm?

      klass = Class.new(Echo) { squishling params: { cache_control: { type: "ephemeral" } } }
      begin
        klass.call
      rescue Squishling::ConfigurationError => e
        check(e.message.include?("cache_control can't be set through params"), "unexpected message: #{e.message}")
        next "refused, pointing to cache:"
      end
      raise "expected ConfigurationError for cache_control"
    }),
    Scenario.new("code_fence: true answers, and squawk says whether the model fenced its reply", lambda {
      calls = []
      klass = Class.new(FencedEcho) { squishling squawk: ->(metadata:, **) { calls << metadata } }
      result = klass.call
      check(result.squished?, "expected an LLM result, got #{result.to_h.inspect}")
      flags = calls.map { |metadata| metadata[:code_fence] }
      check(!flags.empty? && (flags - [true, false]).empty?, "code_fence flags were #{flags.inspect}")
      "answered; fenced replies: #{flags.count(true)} of #{flags.size}"
    }),
    Scenario.new("params the model rejects raise ConfigurationError, not the fallback", lambda {
      klass = Class.new(Echo) { squishling params: LiveHarness.rejected_params }
      begin
        result = klass.call
      rescue Squishling::ConfigurationError => e
        check(e.message.include?("provider rejected the request"), "unexpected message: #{e.message}")
        next "rejected #{LiveHarness.rejected_params.inspect}"
      end
      raise "expected ConfigurationError, got #{result.to_h.inspect}"
    })
  ].freeze
end
