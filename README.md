<h1 align="center">
  <img src="assets/squishling-logo.png" alt="Squishling" width="420">
</h1>

<p align="center">
  <strong><a href="https://coolhand-labs.github.io/squishling/">📖 Read the Squishling explainer →</a></strong>
</p>

[![CI](https://github.com/Coolhand-Labs/squishling/actions/workflows/ci.yml/badge.svg)](https://github.com/Coolhand-Labs/squishling/actions/workflows/ci.yml)
[![Gem Version](https://badge.fury.io/rb/squishling.svg)](https://badge.fury.io/rb/squishling)

**Don't just use AI to write code. Use AI to not need code.** Write code only where it's worth maintaining.

A squished method either runs its implementation, with the LLM as a failover, or routes some callers
through an LLM as a way of eliminating (or discovering) the cost of maintaining them as code.
Either way it returns the same strict-schema-validated, typed result, so callers can't tell the difference.

Think of code as a cache for AI judgment. Every line you write is something to maintain, so the LLM is the
default and code has to earn its place: you build it for the inputs that carry the volume, and the LLM keeps
handling the rest. New to the idea? Read
[Elastic Software](https://everythingengineer.substack.com/p/beginners-write-software-with-ai) or browse the
[talk slides](https://michael.carroll.io/talks/2026/elastic-software/).

Or try it on the [explainer site](https://coolhand-labs.github.io/squishling/):

- [Spectrum slider](https://coolhand-labs.github.io/squishling/#spectrum): drag from traditional software to fully
  LLM and see the tradeoff at each point
- [Token-cost calculator](https://coolhand-labs.github.io/squishling/#number): price your tech debt in tokens
  against code upkeep
- [Walkthrough](https://coolhand-labs.github.io/squishling/#squishling): describe it, tune it, pay for accuracy,
  harden the common shapes

## Use cases

### Zero-code integrations

Accept a new data source today, before anyone writes a parser. Declare what you want back and leave the
method unimplemented: every call goes to the LLM, and its output is validated against your schema.

```ruby
class ShipmentUpdate
  include Squishling

  purpose "Normalize this carrier's tracking webhook into our shipment update."
  output_schema do
    string :status, enum: %w[label_created in_transit out_for_delivery delivered exception]
    string :tracking_number
    string :location
  end
  # No `def call` yet, so every webhook goes to the LLM.
end

update = ShipmentUpdate.call(carrier: "acme-freight", payload: request.raw_post)
update.status        # => "out_for_delivery"
update.squished?     # => true
```

When one carrier carries the volume, write `def call` for it and add
`squish_when { |carrier:, **| carrier != "ups" }`. UPS then takes the hardened path, everything else stays on the
LLM, and callers don't change. See [Hardening a path](docs/routing.md#hardening-a-path).

Validation guarantees the *shape* of the result, not that it's true. Where a wrong value is costly (money,
identity), cross-check it against another source or keep that path hardened.

### Rescue errors your code can't handle yet

Keep the Ruby you have for the inputs it understands, and hand the rest to the LLM instead of failing. When the
parser raises, `squish!` sends this call to the LLM with the error and the parser's own source as context.

```ruby
class InvoiceParser
  include Squishling

  purpose "Extract the invoice fields from the vendor's document."
  append_to_purpose "The Ruby parser that handles well-formed invoices:", self   # this class's source
  output_schema do
    string :invoice_number
    number :total
  end

  def call(vendor:, document:)
    invoice = VendorFormats.fetch(vendor).parse(document)
    result(invoice_number: invoice.number, total: invoice.total)
  rescue VendorFormats::ParseError => e
    squish!(append_to_purpose: "The parser failed on this document; the error is in the context.",
            context: { parse_error: e })
  end
end

InvoiceParser.call(vendor: "acme", document: pdf_text).squished?    # => false (Ruby parsed it)
InvoiceParser.call(vendor: "acme", document: scanned_text).squished? # => true  (recovered by the LLM)
```

Both calls return the same result class. If the LLM can't deliver either, `squish_fallback` decides what to
return, or the error is raised with the original `ParseError` as its cause. See
[Handing off to the LLM](docs/routing.md#handing-off-to-the-llm-with-squish).

To rescue every squished method of a class the same way, declare the error once with
`squish_rescue VendorFormats::ParseError` instead of writing the `rescue`. See
[Rescuing declared errors](docs/routing.md#rescuing-declared-errors-with-squish_rescue).

To hold the hardened path to the same rules as the LLM, add `squish_validate(both_paths: true) { ... }`: a hardened return the
schema or your check rejects goes to the LLM too, with the draft and the problems as context. See
[When the hardened path fails](docs/failures.md#when-the-hardened-path-fails).

### Retire code you no longer need

Go the other way too. Find the parsers and handlers that serve a thin tail of your traffic and squish them. When a
path's monthly token cost is lower than what its code costs to maintain, delete the code and relish the feeling of a
slimmer code base (or let your AI coding agent relish it).

### Measure your tech debt in tokens

Code you haven't written is debt you haven't taken on. A squished path has a running cost you can read off a
meter, so "should we write a parser for this?" becomes arithmetic: what the path costs in tokens each month,
against what it costs to write and maintain the code. Write it when the first number is bigger.

Add and initialize the [`coolhand`](https://github.com/Coolhand-Labs/coolhand-ruby) gem, and it picks up your
squishling calls automatically and measures their accuracy and cost:

```ruby
# Gemfile
gem "coolhand"

# config/initializers/coolhand.rb
Coolhand.configure do |config|
  config.api_key = ENV.fetch("COOLHAND_API_KEY")
end
```

`squished?` tells you which path served a call. Coolhand records your LLM requests and responses; see
[what each tool sees](docs/measuring-tokens.md#privacy). Want to roll your own metrics? Check out
[our guide](docs/measuring-tokens.md) for doing it with other tools.

## Installation

```ruby
gem "squishling"
```

Requires Ruby 3.3+ and an [adapter](docs/adapters.md) to reach a model: the `ruby_llm` gem (2.2+; Squishling uses it
automatically when it is in your bundle), or any OpenAI-compatible endpoint, which needs no extra gem. Squishling no
longer installs or requires `ruby_llm` for you, so add `gem "ruby_llm"` next to it if you use RubyLLM (and
`require "ruby_llm"` before `RubyLLM.configure` if your app doesn't load its Gemfile with `Bundler.require`). With RubyLLM,
configure your provider API keys there as usual. Then choose an adapter, and optionally set a universal model, or an
escalation of models to try in order:

```ruby
Squishling.configure do |config|
  config.adapter = :ruby_llm                 # or { type: :openai_compatible, base_url: "http://localhost:11434/v1" }
  config.default_model = "claude-sonnet-5-5" # falls back to the adapter's default when nil
  # or: config.default_escalation = [{ model: "claude-haiku-4-5", attempts: 2 }, "claude-sonnet-5-5", "claude-opus-5-5"]
  # config.validate_both_paths = true   # squish_validate also judges the hardened path's return (off by default)
  # config.failure_context = false      # the LLM is told why the hardened path failed it (on by default)
end
```

## How it works

A squishling class needs a **purpose** (the system prompt) and an **output schema** (the shape of the result,
validated on both paths). A call takes one of two paths. The **hardened path** is the code you wrote for the method,
with no model call ("hardened" means written as code, not proven robust). The **LLM path** sends the inputs to a model.
`squished?` is true when the LLM produced the result. `squish_fallback` is neither path: it's the last resort after
the LLM fails. See [Hardening a path](docs/routing.md#hardening-a-path). A call to a squished method goes to the LLM when:

- a `squish_when` guard is truthy for these inputs,
- the method has no implementation (it isn't defined, or its own body raises `NotImplementedError`),
- the implementation calls `squish!`, or
- the implementation raises an error a [`squish_rescue`](docs/routing.md#rescuing-declared-errors-with-squish_rescue)
  declares.

Otherwise the implementation runs, and whatever it returns is validated and typed like LLM output.

**Best practice: describe fields in the schema, not the purpose.** Put per-field guidance in a `description:` on
the field (`string :status, description: "..."`, or `optional(:eta, description: "...") { string }`). The model
sees it right where the value goes, and the purpose stays short and about the goal. See
[Describing fields](docs/schemas.md#describing-fields).

## Features

- **One contract, two paths**: hardened returns and LLM output are validated against the same strict schema and
  returned as the same typed `Data` objects. `squished?` tells you which path served a call.
- **Your code as context**: `append_to_purpose` adds sections to the prompt, including a class's or method's
  own Ruby source.
- **[Bring your own adapter](docs/adapters.md)**: Squishling doesn't depend on any one LLM client. Use the
  [RubyLLM](https://rubyllm.com) adapter (OpenAI, Anthropic Claude, Google Gemini, AWS Bedrock, OpenRouter, and more),
  the OpenAI-compatible adapter (OpenAI, Ollama, vLLM, LM Studio, Together, Groq, … over plain HTTP), or write your
  own in one method.
  To develop and test locally with no API key, no network, and no token cost, add
  [`squishling-apple_fm`](https://github.com/Coolhand-Labs/squishling-apple-fm-adapter), which runs your calls on the
  on-device Apple Intelligence model on macOS 26+.
- **Any provider and model**: set a universal, per-class, per-method, or per-call model, plus layered generation params (temperature,
  reasoning effort, top_p, …) and [prompt caching](docs/configuration.md#prompt-caching) (on by default, up to the end of the system prompt; opt out per class, method, or call).
- **Model escalation**: declare an `escalation:` instead of a `model:`, with per-step `attempts:`, `priority:` (models tied on priority take turns going first), provider,
  params, `forward_rejected:`, `retry_temperature:`, and `include_when:` (leave a model out of calls where a Proc is falsy). Invalid output (with its errors fed back) or a provider failure moves on to the next attempt. Steps can
  cross providers, e.g. a local Qwen model on Ollama, then Anthropic Claude Haiku on AWS Bedrock, then Claude Opus:

  ```ruby
  RubyLLM.configure do |config|
    config.ollama_api_base = "http://localhost:11434/v1"
    config.bedrock_api_key = ENV["AWS_ACCESS_KEY_ID"]
    config.bedrock_secret_key = ENV["AWS_SECRET_ACCESS_KEY"]
    config.bedrock_region = "us-east-1"
    config.anthropic_api_key = ENV["ANTHROPIC_API_KEY"]
  end

  class TicketTriager
    include Squishling

    squishling escalation: [
      { model: "qwen3:8b", provider: :ollama, attempts: 2 },   # local and free, tried twice
      { model: "claude-haiku-4-5", provider: :bedrock },       # small hosted model
      { model: "claude-opus-5-5", provider: :anthropic }       # last resort
    ]
    # purpose, output_schema, ...
  end
  ```
- **[Harnesses](docs/harnesses.md)**: choose how a call uses its escalation with `harness:`
  - [`:escalation`](docs/configuration.md#models-and-escalation) (default): try each attempt until one passes
  - [`:squishsum`](docs/harnesses.md#samples): two concurrent samples, accepted only if they agree
  - [`:judged_squishsum`](docs/harnesses.md#the-judge): a chat or Jev judge picks between disagreeing samples
  - [Your own](docs/harnesses.md#custom-harnesses): `Squishling.register_harness` plugs a custom harness into the same
    machinery (samples, judges, `squawk`, `squish_fallback`)
- **[Experiments](docs/experiments.md)**: `squish_experiment` tests one change (a model, a prompt, a harness, or which
  code runs) against the method as declared on a share of live traffic, for a set window, and tags every request
  with its arm so your outer-loop agent can judge it (against the `goal:` you state, if you give one). A failing
  challenger reverts to the champion.
- **Cost caps**: `max_total_output_tokens:` and `max_total_input_tokens:` stop a call that keeps failing from
  spending without limit (see [Capping a call's cost](docs/failures.md#capping-a-calls-cost-token-budgets)).
- **Output contracts**: beyond the strict schema, conditional rules (`given`) and Ruby checks (`squish_validate`)
  reject bad output and trigger the next attempt. With `both_paths`, they hold the hardened path to the same rules.
- **The hardened path as a draft**: when the hardened path raises a declared error ([`squish_rescue`](docs/routing.md#rescuing-declared-errors-with-squish_rescue))
  or its return is rejected ([`both_paths`](docs/failures.md#when-the-hardened-path-fails)), the LLM gets the call with the error or
  the draft and the problems (and is [told why](docs/failures.md#what-the-llm-is-told-about-the-failure-squish_failure_context)
  when a guard sent it instead), and returns the same typed result.
- **Defined failure behavior**: provider errors become `Squishling::LLMError` (a rate limit is a `RateLimitError` carrying `retry_after`), and `squish_fallback` lets you decide
  what to return when every attempt fails.
- **Observability**: the opt-in [`squawk`](docs/failures.md#observing-every-attempt-squawk) hook sends each attempt's
  raw output (or only the rejected and retried ones), and the end of a call that a token budget or a disagreement
  stopped, to your error tracker (or to your outer-loop agent, if it defines `report`). Model output stays out of error messages and logs otherwise.
- **Opt-in context**: only method arguments, the instance state you name with `squish_context`, the `context:` you
  pass to `squish!`, and the source you choose to append are sent to the provider. The one addition: when
  [escalation](docs/configuration.md#models-and-escalation) moves to the next step, that step also sees the previous
  model's rejected output, unless the step sets `forward_rejected: false`.

## Documentation

- [Explainer site](https://coolhand-labs.github.io/squishling/): interactive walkthrough, spectrum slider, and
  token-cost calculator
- [Configuration](docs/configuration.md): options, models and escalation, providers, generation params, inheritance
- [Adapters](docs/adapters.md): the RubyLLM and OpenAI-compatible adapters, mixing them in one escalation, and your own
- [Routing](docs/routing.md): when a call goes to the LLM, `squish!`, `append_to_purpose`, hardening a path,
  what the LLM sees
- [Inputs](docs/inputs.md): pass files (PDFs, images, a fax), HL7, or FHIR as they are, and filter or rewrite
  everything sent with `squish_sanitize`
- [Images](docs/images.md): what the model sees of an image, and the `Squishling::Image` class
- [Apprentice mode](docs/apprentice.md): return the hardened result and run the LLM alongside it, on every call or a
  sample, to measure the model against your mature code (with Coolhand Labs feedback)
- [Experiments](docs/experiments.md): A/B test one change to a squished method (a model, a prompt, a harness, or which
  code runs) on live traffic, champion against challenger, judged by your outer-loop agent
- [Output schemas](docs/schemas.md): schema forms, strict mode, typed results, optional vs. empty, contracts
- [Failure handling](docs/failures.md): escalation, `squish_validate`, a failed hardened path (`both_paths`), error classes, fallbacks
- [Harnesses](docs/harnesses.md): escalation, squishsum, judges (chat or Jev), and custom harnesses
- [Verifying squished classes](docs/verifying.md): `Squishling.verify!`, a rake task, and an RSpec matcher that check
  every class ahead of runtime, without a request
- [Naming and collisions](docs/naming.md): the methods `include Squishling` adds and what happens when a name is taken
- [Measuring token spend](docs/measuring-tokens.md): see what each squished path costs, with Coolhand Labs,
  the `squawk` hook, your own outer-loop agent, or OpenTelemetry
- [Outer-loop agents](docs/outer-loop-agents.md): wrap every provider request, and the built-in [Coolhand Labs](docs/coolhand.md) outer-loop agent
  that files each call under its workload and template
- [Security](docs/security.md): how Squishling recognizes model output before using it (LangSec), what it bounds, and
  what it can't promise
- [Testing](docs/testing.md): `require "squishling/testing"`: a scripted adapter, call assertions, result and error
  stubs, and schema-driven fixtures, for Minitest and RSpec
- [Language specs (proposed)](docs/spec/README.md): the Ruby DSL as a reference spec, and design specs for Java, C#, Python,
  and TypeScript ports
- [Live examples](examples/README.md): end-to-end tests against Anthropic Claude Haiku and OpenAI GPT-6 Luna

## Development

```sh
bin/setup
bundle exec rake        # RSpec (offline; adapters are faked or stubbed) + RuboCop
```

See [AGENTS.md](AGENTS.md) for repo conventions, and [SECURITY.md](SECURITY.md) for reporting vulnerabilities.
Have a suggestion to improve Squishling? [Open an issue](https://github.com/Coolhand-Labs/squishling/issues).

## Credits

Inspired by [Elastic Software](https://everythingengineer.substack.com/p/beginners-write-software-with-ai); see also
the [talk slides](https://michael.carroll.io/talks/2026/elastic-software/) from XO Ruby NYC 2026.

## License

Apache-2.0

---

<p align="center">
  This open source project is supported by <a href="https://coolhandlabs.com/">Coolhand Labs</a>.<br><br>
  <a href="https://coolhandlabs.com/"><img src="assets/coolhand-labs.png" alt="Coolhand Labs" width="220"></a>
</p>
