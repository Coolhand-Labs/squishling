# Configuration

Squishling sends requests through an [adapter](adapters.md): [RubyLLM](https://rubyllm.com) (OpenAI, Anthropic
Claude, Google Gemini, AWS Bedrock, OpenRouter, and any other provider RubyLLM supports), any OpenAI-compatible
endpoint, or your own. With none configured it uses RubyLLM when the `ruby_llm` gem is in your bundle. For RubyLLM,
configure provider API keys there first (`require "ruby_llm"` first if your app doesn't use `Bundler.require`):

```ruby
RubyLLM.configure do |config|
  config.anthropic_api_key = ENV.fetch("ANTHROPIC_API_KEY", nil)
  config.openai_api_key = ENV.fetch("OPENAI_API_KEY", nil)
end
```

Then configure Squishling:

```ruby
Squishling.configure do |config|
  config.adapter = :ruby_llm                   # or :openai_compatible, or your own: see Adapters
  config.default_model = "claude-sonnet-5-5"   # or default_escalation, below
  config.default_provider = nil
  config.default_params = { temperature: 0 }
  config.default_harness = :escalation
  config.validate_both_paths = true   # squish_validate also judges the hardened path's return, so both paths meet the same rules
  config.failure_context = true       # (the default) the LLM is told why the hardened path failed it; false sends none of it
  config.logger = Rails.logger
end
```

| Option | Default | Description |
|---|---|---|
| `adapter` | `nil` (RubyLLM, when its gem is available) | How requests reach a model: `:ruby_llm`, `:openai_compatible`, a [registered](adapters.md#writing-your-own) name, a Hash with `type:` and that adapter's options, or an adapter instance. A list of those, e.g. `[{ type: :apple_fm }, :ruby_llm]`, uses the first that is registered and `available?`; none usable is a `ConfigurationError` at the first call. The `SQUISHLING_ADAPTER` environment variable overrides all of it. See [Adapters](adapters.md) and [Choosing from candidates](adapters.md#choosing-from-candidates-and-squishling_adapter). |
| `adapters` | `{}` | More adapters by name, for escalation steps that pick one with `adapter:`. Each value is an adapter, a registered name, or a Hash with `type:` (not a list). See [Mixing adapters](adapters.md#mixing-adapters-in-one-escalation). |
| `default_model` | `nil` | The universal model (a single attempt) for every squishling class that doesn't declare one. `nil` uses the adapter's own default (RubyLLM's `default_model`; the OpenAI-compatible adapter's `default_model:` option). |
| `default_escalation` | `nil` | The universal [escalation](#models-and-escalation): models tried in order. Assigning it clears `default_model`, and vice versa. |
| `default_provider` | `nil` | The provider for `default_model`/`default_escalation` steps that don't name one. What it means depends on the adapter: RubyLLM needs it only for models missing from its registry (see below); the OpenAI-compatible adapter ignores it. |
| `default_params` | `{}` | Generation params for every call (temperature, reasoning effort, top_p, …), overridable per class, per method, and per escalation step. See [Generation params](#generation-params). |
| `default_cache` | `:system` | Asks the provider to cache the stable prompt on every request: `:system` (up to the end of the system prompt), `true` (up to the end of the whole request), `false`, or a Hash of options such as `{ scope: :system, ttl: "1h" }`. Overridable per class, per method, per escalation step, and per `squish!` call. See [Prompt caching](#prompt-caching). |
| `default_code_fence` | `false` | Whether a reply wrapped in a markdown code fence (```` ```json ... ``` ````) is accepted. Off, a fenced reply is invalid output, retried or escalated like any other; `true` accepts exactly that one wrapper. Overridable per class, per method, and per escalation step. See [Code-fenced replies](#code-fenced-replies-code_fence). |
| `default_max_total_output_tokens`, `default_max_total_input_tokens` | `nil` (no limit) | The most output (or input) tokens one call may use across all its requests; once reached, the call raises `BudgetExhaustedError` instead of making another attempt. Overridable per class (`squishling max_total_output_tokens: ...`), per method, and per `squish!` call. See [Capping a call's cost](failures.md#capping-a-calls-cost-token-budgets). |
| `budget_counts_cache_reads` | `false` | Whether the input tokens a request reads from the provider's prompt cache count toward `max_total_input_tokens`. Off by default, since reads are cheap; tokens written to the cache always count. Global only. See [Capping a call's cost](failures.md#capping-a-calls-cost-token-budgets). |
| `squawk` | `nil` | A callable run after every LLM attempt (see `squawk_on`), and once more when a token budget or a disagreement stops the call, with the raw output, for sending it to an error tracker or tracing tool. Also settable per class and per method. See [Observing every attempt](failures.md#observing-every-attempt-squawk). |
| `squawk_on` | `:all` | Which attempts reach the `squawk` hook: `:all`, `:rejections` (errors only), `:retries` (errors plus any accepted attempt after the first), `:final` (the last attempt the escalation allows), or a list of them (any one holding runs the hook). A call [stopped](failures.md#a-call-that-is-stopped) by a token budget or a disagreement is always reported. Also settable per class and per method. |
| `outer_loop_agent` | `nil` | An around-style hook for every provider request: `:coolhand` (or `{ type: :coolhand, raise_errors: true }` to [fail loudly](coolhand.md#raise_errors-for-development) in development), any object responding to `around(call)`, or `false` for none. `nil` uses the [Coolhand outer-loop agent](coolhand.md) when the `coolhand` gem is configured. An agent that also defines `report(output:, metadata:, error:)` is sent `squawk`'s reports (and only then sees output). See [Outer-loop agents](outer-loop-agents.md). |
| `apprentice_report` | `nil` | The report hook of every [apprentice](apprentice.md) that doesn't declare its own `report:`: a callable taking keywords (`ruby:`, `llm:`, `match:`, `outcome:`, `error:`, `inputs:`, `metadata:`). |
| `apprentice_runner` | `:inline` | Where an [apprentice's](apprentice.md#running-it-in-the-background) shadow run happens: `:inline` (on the caller's thread, after the hardened result), `:thread` (the built-in background pool), a `Squishling::Apprentice::ThreadRunner`, or any callable that takes the job and calls it. |
| `apprentice_report_baseline_output` | `true` | Set `false` to keep every [apprentice's](apprentice.md#coolhand-labs) hardened result in the process: no outer-loop agent is given it, so the [Coolhand agent](coolhand.md#shadow-tests-paired-exposures) sends no `baseline_output` and no `revised_output`. An `apprentice_mode: { report_baseline_output: }` on a class or method overrides it (the method's over the class's). |
| `apprentice_enabled` | `true` | Set `false` to stop every [apprentice](apprentice.md#turning-it-off) shadow run, whatever the classes declare (a kill switch). |
| `experiments_enabled` | `true` | Set `false` to send every call to the champion of its [experiment](experiments.md#lifecycle), whatever the classes declare (a kill switch). `Squishling::Testing` sets it `false` for a test suite. |
| `coolhand_rejection_feedback` | `true` | Whether the [Coolhand outer-loop agent](coolhand.md#validation-feedback) sends a `dislike` feedback for each message of every rejected response. Set `false` to leave rejections out of Coolhand. Global only. |
| `default_harness` | `nil` (`:escalation`) | How every squishling class that doesn't declare its own uses its escalation: `:escalation`, `:squishsum`, `:judged_squishsum`, a [registered custom harness](harnesses.md#custom-harnesses), or a Hash with `type:` and options. See [Harnesses](harnesses.md). |
| `validate_both_paths` | `false` | Whether the schema and `squish_validate` hold the hardened path's return too, so both paths meet the same rules, and a hardened return they reject is handed to the LLM with the draft and the problems. A class decides for itself with `squish_validate both_paths: true` or `false`. See [When the hardened path fails](failures.md#when-the-hardened-path-fails). |
| `failure_context` | `true` | Whether the LLM is told why the hardened path failed it: what a rejected hardened return was and what was wrong with it, or which built-in guard kept the call from the hardened path. It goes in the first user message, ahead of the input, never in the system prompt. A class decides for itself with `squish_failure_context true` or `false`, which beats this. See [What the LLM is told about the failure](failures.md#what-the-llm-is-told-about-the-failure-squish_failure_context). |
| `failure_context_max_result_chars`, `failure_context_max_messages` | `4_000`, `20` | The most of the hardened path's result sent (its JSON, cut with `...`), and the most failure messages sent (the rest are summarized in one line). Positive Integers. |
| `sanitizer` | `[]` | A callable, or a list of them, run over everything every squished call sends, before any class's or method's own: filter, redact, or convert inputs. Keywords `value:`, `path:`, `reject:`. None can be switched off. See [Sanitizing inputs](inputs.md#sanitizing-inputs). |
| `max_files`, `max_file_bytes`, `max_total_file_bytes` | `20`, `20_000_000`, `100_000_000` | The most files one call may send, the most bytes in one, and the most bytes in all of a call's files together; `nil` lifts a limit. A call over one raises `InputRejectedError` before any request. `Image.from_path` holds a file to `max_file_bytes` too. See [Limits](inputs.md#limits). |
| `logger` | `nil` | Any `Logger`. Debug lines when a call routes to the LLM, warnings on each escalation and when a fallback is used. Never includes the raw model response; see [what ends up in errors and logs](failures.md#what-ends-up-in-errors-and-logs). |

Transport-level retries (rate limits, 5xx, timeouts) belong to the adapter: RubyLLM's own
(`RubyLLM.config.max_retries`, `request_timeout`), or the OpenAI-compatible adapter's `max_retries:` option.

> **`max_retries` was removed.** The escalation now decides how many attempts run, and setting
> `config.max_retries` raises `ConfigurationError`. The old default (`max_retries = 1`, two attempts on one model) is
> `default_escalation = [{ model: "your-model", attempts: 2 }]`. A plain `model:` now makes one attempt.

## Models and escalation

Declare **either** a `model:`, one model with a single attempt, **or** an `escalation:`, the models to try in
order. When an attempt fails (invalid output, a [`squish_validate`](failures.md#output-checks-squish_validate)
rejection, or a provider failure), the call moves on to the next attempt. It stops at the first valid output, or
raises once the last attempt fails.

```ruby
Squishling.configure do |config|
  config.default_escalation = [
    { model: "claude-haiku-4-5", attempts: 2 },   # attempts 1-2: same conversation, told what was wrong
    "claude-sonnet-5-5",                          # attempt 3: fresh chat, shown Haiku's last output and errors
    "claude-opus-5-5"                             # attempt 4
  ]
end
```

Each step is a model name, or a Hash with:

| Key | Default | Description |
|---|---|---|
| `model:` | required | The model id. |
| `attempts:` | `1` | How many attempts this step gets before escalating to the next one. |
| `priority:` | position | An Integer; steps run lowest first. Give every step a `priority:` or none. Steps with the same priority are one tier (see [Rotating models](#rotating-models-within-a-priority)). Gaps are fine. `order:` is the deprecated name for it. |
| `rotate:` | `true` | Set `false` on a step to keep its tier in the order written instead of rotating it. |
| `include_when:` | always | A Proc that leaves this step out of any call where it returns falsy (see [Excluding a model per call](#excluding-a-model-per-call)). |
| `provider:` | the level's `provider:` | See [Providers](#providers-and-newly-released-models). |
| `adapter:` | `config.adapter` | The name of an adapter from `config.adapters` that makes this step's requests, so one escalation can mix adapters. See [Mixing adapters](adapters.md#mixing-adapters-in-one-escalation). |
| `retry_temperature:` | none | A Numeric `temperature` for this step's retries in the same chat (not its first attempt), to nudge a model that keeps sending the same rejected reply. Don't use it on a step that sets `thinking`, since reasoning models reject `temperature`. |
| `forward_rejected:` | `true` | Set `false` to start this step from the original input alone, without the previous step's rejected output and its errors (see below). |
| `code_fence:` | the level's `code_fence:` | `true` accepts this model's reply in a markdown code fence, `false` refuses it, whatever the method, class, or configuration says (see [Code-fenced replies](#code-fenced-replies-code_fence)). Models differ in whether they fence, so it belongs to the step. |
| `params:` | `{}` | [Generation params](#generation-params) for this step, merged over the class and method params key by key. |
| `cache:` | the level's `cache:` | [Prompt caching](#prompt-caching) for this step: `false`, `true`, `:system`, or a Hash of options. It replaces the level's value, since caching behaves differently per model and provider. |

Without `priority:`, steps run in the order written. With it, the order is explicit and doesn't depend on position:

```ruby
squishling escalation: [
  { model: "claude-opus-5-5",   priority: 30, params: { thinking: { effort: :high } } },
  { model: "claude-haiku-4-5",  priority: 10, attempts: 2 },
  { model: "gemma-4b",          priority: 10 },
  { model: "claude-sonnet-5-5", priority: 20 }
]
```

**Best practice:** number priorities 10, 20, 30, and so on, so a model can be slotted in between later (a `15`)
without renumbering the rest. Haiku and Gemma share the lowest priority here, so they take turns going first (see below).

### Rotating models within a priority

Give several models the same `priority:` and they share a tier. Each call rotates which of them goes first, so
every model gets an even share of the real work over many calls, a fair test of how well each handles it:

```ruby
squishling escalation: [
  { model: "claude-haiku-4-5",  priority: 10 },
  { model: "gemma-4b",          priority: 10 },
  { model: "claude-sonnet-5-5", priority: 20 }
]
# call 1: haiku, gemma-4b, sonnet    call 2: gemma-4b, haiku, sonnet    call 3: haiku, gemma-4b, sonnet
```

- If the model that goes first fails (invalid output or a provider failure, after its own `attempts:`), the other
  models in the tier are tried, in rotated order, before the call escalates to the next priority.
- Each class and method counts its own calls (`AClass#a`, `AClass#b` and `BClass#a` rotate independently), shared across
  threads, but not across processes: each process (a Puma worker, say) starts its own count at the first model, and it
  restarts with the process. A `squish!` whose own escalation has a rotating tier counts against its method too.
- A tier rotates by its declared order, so ties keep the order they were written in. A tier with a single model
  never rotates, and neither does an escalation without `priority:`. `rotate: false` on any step of a tier keeps the
  whole tier in the order written, whatever its other steps say.
- Rotation also moves which stages the [`:squishsum` and `:judged_squishsum`](harnesses.md) harnesses sample first.

### Excluding a model per call

`include_when:` takes a Proc, called like a `squish_when` guard: against the instance, with the method's inputs as
keywords. A step whose Proc returns falsy is left out of that call's escalation, for example a model without a BAA:

```ruby
squishling escalation: [
  { model: "gpt-5", include_when: ->(client:, **) { !client.needs_a_baa_model? } },
  "claude-sonnet-5-5"
]
```

- Steps are filtered before rotation, so a tier rotates only between the models still eligible for the call. A step
  that is excluded takes no part in its tier, so an excluded `rotate: false` step no longer pins it.
- A call whose steps are all excluded raises `ConfigurationError`. It is never retried or passed to `squish_fallback`.
- It applies wherever an escalation is declared (class, method, `default_escalation`, or `squish!`), but not to a judge
  or harness step, which are single steps.
- The Proc runs on the calling thread. An exception it raises propagates unwrapped.

`params:` on a step let one step switch to a reasoning model that rejects sampling params:

```ruby
squishling params: { temperature: 0 },
           escalation: ["gpt-5-mini", { model: "gpt-6-luna", provider: :openai,
                                        params: { temperature: nil, thinking: { effort: :high } } }]
```

### Which model or escalation applies

The first level that declares a `model:` or an `escalation:` supplies the whole thing (levels aren't merged):

1. per call: `squish!(model: ...)` or `squish!(escalation: ...)` (see [Per-call overrides](#per-call-overrides)), or the same options of a [`squish_rescue`](routing.md#rescuing-declared-errors-with-squish_rescue) for a rescued call
2. per method: `squish :name, model: ...` or `escalation: ...`
3. per class: `squishling model: ...` or `escalation: ...` (inherited by subclasses)
4. universal: `Squishling.config.default_model` or `default_escalation`
5. the adapter's default model (RubyLLM's `default_model`, or the OpenAI-compatible adapter's `default_model:`; a single attempt)

```ruby
class InvoiceParser
  include Squishling
  squishling escalation: %w[claude-sonnet-5-5 claude-opus-5-5]   # class escalation

  squish :classify, model: "claude-haiku-4-5" do                 # one cheap attempt for this method
    string :category
  end
end
```

Passing both `model:` and `escalation:` in one declaration raises `ConfigurationError`, and so does a list passed as
`model:`. Across separate declarations (a reopened class, or two config assignments), the latest one wins.

Consecutive attempts of the same step (same model, provider, adapter, params, `cache:`, `code_fence:`, `forward_rejected:`, and `retry_temperature:`, e.g. `attempts: 2`)
continue one conversation. Moving to a different step starts a fresh chat with the original input plus the previous
output and why it was rejected, so no provider-specific history crosses providers. That rejected output is
model-generated and is sent to the next step's provider, even when it is a different one, truncated to 4,000
characters. If you don't want a step to see it (say, because the next step is a different provider), set
`forward_rejected: false` on that step and it starts from the original input only. Configuration errors (bad
credentials, an unknown model, a request the provider rejects) never move to the next attempt. A retry that returns
exactly the reply the step was just told was invalid skips the step's remaining attempts and moves to the next step, and so does a rate limit (a `RateLimitError`, HTTP 429), since the same model would hit it again. See [Failure handling](failures.md).

## Providers and newly released models

This section is about the RubyLLM adapter; the OpenAI-compatible adapter takes model names as given and ignores
`provider:`.

RubyLLM looks models up in its bundled registry. To use a model that isn't there yet, such as a newly released
OpenAI or Anthropic model, name its provider next to it. Squishling then tells RubyLLM to assume the model exists:

```ruby
squishling model: "gpt-7-preview", provider: :openai
squish :triage, model: "claude-haiku-4-5", provider: :anthropic
Squishling.configure { |c| c.default_model = "gpt-7-preview"; c.default_provider = :openai }
```

A provider is paired with the model or escalation declared at the same level, and applies to that escalation's steps
that don't name their own. A model never inherits a provider meant for a different model: a per-method model doesn't
take the class's provider, and a subclass that declares its own `model:` or `escalation:` doesn't take its parent's
(a subclass that only changes params or the purpose keeps the parent's model and provider together). For models that
are in the registry, a provider is optional and the normal registry lookup is kept.

A `provider:` with no model beside it would apply to nothing, so it raises `ConfigurationError`:
`squish ..., provider: ...` needs a `model:` or `escalation:` in the same call (as `squish!` always has), and
`squishling provider: ...` needs one in the call or already declared on that same class (not inherited). Set the
provider next to the model, or, for the configured default model, use `config.default_provider`.

## Generation params

`params` holds generation settings. Set them at any of three levels, plus per step in an
[escalation](#models-and-escalation); each level overrides the one above it **key by key**:

```ruby
Squishling.configure { |c| c.default_params = { temperature: 0 } }   # every call

class VisitSummarizer
  include Squishling
  squishling params: { temperature: 0.1, top_p: 0.9 }               # this class (and subclasses)

  squish :brainstorm, params: { temperature: 0.9 } do               # one method: temperature 0.9, top_p 0.9
    array :ideas, of: :string
  end
end
```

| Key | Sent as |
|---|---|
| `temperature` | RubyLLM's `with_temperature`; `temperature` in the request body for OpenAI-compatible endpoints |
| `max_output_tokens` | RubyLLM's `with_max_output_tokens` (translated to each provider's own field); `max_completion_tokens` (or `max_tokens`) for OpenAI-compatible endpoints |
| `thinking` | RubyLLM's `with_thinking`: `true` (the model's default), `false` (off), or options such as `{ effort: :low }`, `{ budget: 1024 }`, `{ display: :omitted }`. OpenAI-compatible endpoints take only `{ effort: }`, as `reasoning_effort`. |
| anything else (`top_p`, `seed`, `service_tier`, Gemini's `generationConfig`, …) | merged into the provider request as-is (via `with_provider_options` in RubyLLM), in that provider's own field names |

- **No params means provider defaults.** Squishling sends nothing unless you set it. For structured
  extraction on non-reasoning models (e.g. Anthropic Claude Haiku), a low temperature reduces run-to-run
  variance.
- **Thinking counts against `max_output_tokens`** on providers that bill it as output: leave room for the thinking
  budget plus the answer. With `thinking: { budget: 8192 }` and `max_output_tokens: 8192`, a reply that uses its full
  budget is cut off before any JSON, which shows as [`InvalidOutputError#truncated?`](failures.md#a-cutoff-or-a-wrong-answer).
- **Reasoning models** (e.g. OpenAI GPT-6 Luna) usually reject sampling params like `temperature` and `top_p`;
  tune `thinking: { effort: }` instead. Anthropic requires `temperature` to be 1 (or unset) when `thinking` is on.
- **Unsetting an inherited key:** set it to `nil` to send nothing for that key, so the provider default applies.
  This is useful when one method switches to a model that rejects a class-level temperature:

  ```ruby
  squish :triage, model: "gpt-6-luna", provider: :openai, params: { temperature: nil, thinking: { effort: :low } }
  ```

- Keys that Squishling or the adapter control (`model`, `messages`, `input`, `instructions`, `system`, `stream`,
  `response_format`, `text`, `output_config`, `output_format`, `tools`, `tool_choice`, `functions`, `function_call`,
  `schema`, `preset` (Perplexity's, which swaps the model and its instructions), `conversation`,
  `previous_response_id`, `prompt`, and the camelCase and plural spellings other providers use, such as
  `systemInstruction`, `cachedContent`/`cached_content`, `toolConfig`/`tool_config`, `outputConfig`,
  `inputs`, …) raise `ConfigurationError`, because they would override the model, the conversation, or the strict
  output format.
- Reserved names are matched without regard to ASCII letter case, at the top level and inside the recognized
  containers below (`Tools` and `Response_Format` raise like `tools` and `response_format`). Other spellings, such as
  one that differs by a separator or by a non-ASCII letter, are different keys. Other provider options keep their
  spelling.
- The OpenAI Responses keys `conversation`, `previous_response_id`, and `prompt` are reserved because they pull
  server-held conversation state or a stored prompt template into the request, replacing what Squishling builds
  (use `purpose` for instructions). Anthropic Claude's legacy `output_format` is reserved alongside `output_config`
  (use `output_schema` for the response format).
- Amazon Bedrock Converse's `additionalModelRequestFields` remains available for model-specific options. RubyLLM
  renders the strict schema in the separate top-level `outputConfig` field.
- **Nested containers** such as Gemini's `generationConfig` (and `generation_config` for Gemini Interactions) and
  Mistral Conversations' `completion_args` accept ordinary settings, but reject the keys inside them that carry the
  output format or tools (`responseMimeType`, `responseSchema`, `responseJsonSchema`, `response_format`, `tools`,
  `tool_choice`, `toolConfig`, and their snake_case spellings). Use `output_schema` instead:

  ```ruby
  squishling params: { generationConfig: { topK: 5 } }                      # ok
  squishling params: { generationConfig: { responseMimeType: "text/plain" } } # ConfigurationError
  ```

- If a provider rejects a param, the call raises `Squishling::ConfigurationError` naming the params. It isn't
  retried or sent to `squish_fallback`. See [Failure handling](failures.md).

## Prompt caching

Squishling puts the stable text (the purpose and the note on the inputs) in the system prompt and the
per-call data in the user message, which is the order provider prompt caches want. With the RubyLLM adapter, caching is
on by default, and the cache point goes at the end of the system prompt (`:system`): Anthropic Claude (whose caching is
opt-in) caches the stable prompt, and every later call with the same prompt reads it back, whatever its data. The
OpenAI-compatible adapter and the separate Apple FM and Claude Code adapters ignore the setting, and providers that
cache on their own (OpenAI, Google Gemini) still do.

`cache` is `:system`, `true`, `false`, or a Hash of options for the provider (`{ ttl: "1h" }`). Each level overrides the
one above it, and `nil` inherits; a Hash replaces the level above's rather than merging into it:

- **`:system`** (the default) caches up to the end of the system prompt. Per-call data is never written to the cache,
  so a class called with a different document each time pays the cache-write premium once and reads the prompt back
  on nearly every call. A retry within a step, and any other step on the same model, re-sends the system prompt
  first, so it reads it too.
- **`true`** caches up to the end of the whole request, per-call data included. It only pays back when a later request
  shares that whole prefix: a long conversation re-sent across retries, or a class whose calls repeat the same input.
  Otherwise every call writes a cache entry nothing reads.
- **A Hash** takes the provider's options (`ttl:`) and a `scope:` of `:system` or `:request` (the whole request, as with
  `true`; the default for a Hash). `:system` is shorthand for `{ scope: :system }`; to keep the system scope and set a
  lifetime, write `{ scope: :system, ttl: "1h" }`. A bare `{ ttl: "1h" }` is request scope, so at any level it
  replaces the `:system` default and moves that call to the whole request. With the RubyLLM adapter, `:system` scope
  takes only `ttl:` as an option; other provider options (OpenAI's `key:`, say) need request scope.

```ruby
Squishling.configure { |c| c.default_cache = false }              # every call (default: :system)

class Triager
  include Squishling
  squishling cache: false                                         # this class (and subclasses)

  squish :triage, cache: { scope: :system, ttl: "1h" } do         # one method
    string :priority
  end
end

squish!(cache: false, escalation: ["claude-opus-5-5"])            # one hand-off
# escalation: [{ model: "claude-haiku-4-5", cache: false }, "claude-sonnet-5-5"]   # one step
```

- **Writing a cache entry costs extra.** Anthropic charges a premium for the write (about 1.25x the input price for the
  5-minute lifetime, more for `ttl: "1h"`) and pays it back only when a later request reads the entry. A class with a
  long prompt that is called once and never again costs slightly more with caching on; set `cache: false` for it.
  `:system` keeps that to the stable prompt; `true` also writes each call's data.
- **Not every model takes cache controls.** A model that can't cache may reject them (a provider 400, which is a
  `ConfigurationError`, never retried); set `cache: false` for it, per class, method, or escalation step. Whether a
  model takes them is for the adapter, and so for RubyLLM, to know: with the RubyLLM adapter, AWS Bedrock takes a
  cache point only for Claude and Nova models, so for any other Bedrock model (Llama, Mistral, and so on) set
  `cache: false`. The default now sends one, where 0.7.0's did not for such models.
- **A prefix below the model's minimum is not cached.** Providers ignore caching under a model-specific minimum, so a
  short prompt is a harmless no-op, not an error.
- **An option the provider doesn't take raises `ConfigurationError`** when the request is made (Anthropic accepts `ttl`,
  for instance). Explicit Gemini content caches (`id:`) are not supported.
- **`cache_control` can't be set through `params:` with the RubyLLM adapter.** It would put a cache point on the whole
  request, which is what `cache: true` or `cache: { scope: :request }` is for; the call raises `ConfigurationError`
  pointing to `cache:`, before any request. The OpenAI-compatible adapter doesn't act on `cache`, so it passes a
  `cache_control` param on to the server like any other. A routing hint such as OpenAI's `prompt_cache_key` doesn't move
  the cache point and is allowed everywhere.
- **Judgments** (`type: :judgment` judges) don't use a chat, so they are never cached.
- **Token budgets** count the tokens written to the cache but not those read back, so a hit doesn't spend
  `max_total_input_tokens`; `budget_counts_cache_reads = true` counts reads too.
- **See whether it hits** in `cache_read_tokens` and `cache_write_tokens`: they are in `squawk`'s `usage` and on the
  [outer-loop agent](outer-loop-agents.md#what-yield-returns)'s `Usage` (nil when the provider reports none).

## Code-fenced replies (`code_fence:`)

A strict-schema reply is JSON and nothing else. A model that wraps it in a markdown code fence (```` ```json ... ``` ````)
is ignoring the structured-output contract, so by default a fenced reply is **invalid output**: it fails with
`response was not valid JSON (at line 1 column 1)`, goes back to the model with that message, and is retried or
escalated like any other bad reply. It also shows in [`squawk`](failures.md#observing-every-attempt-squawk) as a
rejection, instead of passing as a healthy call.

`code_fence: true` accepts one form, and only that one: optional whitespace, a line of three backticks with an optional
`json` after them, the JSON, a line of three backticks, optional whitespace. Text before or after the fence (`Here you
go:`, `Hope that helps.`), another language tag (```` ```python ````), a second fence, or a fence that isn't closed is
still invalid output. What is inside is then parsed and validated as strictly as an unfenced reply. It is a setting per
model, class, method, or configuration, and `false` turns off what a level above says:

```ruby
Squishling.configure { |c| c.default_code_fence = true }          # every call (default: false)

class TicketTriager
  include Squishling

  squishling escalation: [
    { model: "llama-3.3-70b", provider: :openai, code_fence: true },   # this local model fences its replies
    "claude-sonnet-5-5"                                                # this one answers bare, and is held to it
  ]

  squish :summarize, code_fence: true do                           # one method
    string :summary
  end
end

class StrictTriager < TicketTriager
  squishling code_fence: false                                     # this class and its subclasses, whatever the config says
end
```

The most specific level that declares it wins: the escalation step, then the method, then the class (subclasses
inherit it), then `default_code_fence`. A `squish!` call keeps the setting of the method it is in, and its own
`escalation:` steps can set `code_fence:`.

Turn it on for a model or server with no native structured output: an [OpenAI-compatible adapter](adapters.md) on
`structured_output: :json_object` or `:none` (the schema is then only in the prompt), or a small local model that wraps
JSON out of habit. With `:json_schema` structured output the provider returns bare JSON, and you should leave it off.

Where a fence is accepted, it is visible so a team can see how often a model does it: the debug line
`[Squishling] Class#method <model> replied in a code fence, which code_fence: true accepts` goes to `config.logger`
(never the reply), and `squawk`'s `metadata[:code_fence]` is `true` for that attempt (and `false` otherwise), also when
the fenced reply was then rejected for another reason. `Squishling::Testing.validate` and the scripted replies of the
[test helpers](testing.md) use the same check, so a fenced reply in a test is invalid unless the class accepts it.

## Inheritance

Subclasses inherit the model or escalation and its provider (as a pair), harness, generation params (merged key by key), prompt caching, `code_fence:`, token budgets (limit by limit), purpose, output schema,
`squish_when` guards, `squish_context` names, `squish_validate` (and its `both_paths:` scope), `squish_failure_context`, `squish_fallback`, every `squish_rescue` declaration,
[`apprentice_mode:`](apprentice.md), [`call_id:`](outer-loop-agents.md#declaring-the-call-id), and every `squish` declaration.
Overrides in a subclass, including
overridden methods, are routed the same way.

`append_to_purpose` sections are added to, not replaced: a subclass's sections follow its parent's, and
`append_to_purpose false` drops the inherited ones. See [Appending to the purpose](routing.md#appending-to-the-purpose).

## Per-call overrides

Inside a squished method, `squish!` sends the call to the LLM with its own `purpose:`,
`append_to_purpose:`, `context:`, `model:` or `escalation:` (with `provider:`), `params:`, `cache:`, `harness:`, and
`max_total_output_tokens:`/`max_total_input_tokens:`. Each layers over the method and class
settings the same way they layer over each other. (`code_fence:` is not one of them: a hand-off keeps the method's
setting, and a step in its `escalation:` can set its own.) See [Handing off to the LLM](routing.md#handing-off-to-the-llm-with-squish).
