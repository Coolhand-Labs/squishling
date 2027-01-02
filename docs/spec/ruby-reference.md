# Squishling Ruby reference spec

The language-neutral baseline for every Squishling port. It describes the Ruby gem as it stands (v0.10.x). It is the
input to the [translation guide](translation-guide.md), and each target-language spec cites its feature (`F-*`) and
invariant (`INV-*`) IDs.

It is a reference, not a user guide. The user-facing docs live in [`docs/`](..) and the code in `lib/squishling/`.
Where this spec and the code disagree, the code wins and this spec is a bug.

## How to read this spec

- **Feature IDs** (`F-AREA-NN`) name one observable capability. Each has a one-line semantics statement, the Ruby form, and a tier.
- **Invariant IDs** (`INV-NN`) are behavior contracts that every port must preserve (section 14). Feature semantics can
  be reshaped; invariants cannot.
- **Tiers** say what a port must deliver:

| Tier | Meaning |
|---|---|
| **Core** | Required for a port to call itself Squishling. It is in the first release. |
| **Extended** | A planned part of the product. It is specified now, so Core doesn't foreclose it, and shipped later. |
| **Ruby-only** | Depends on a Ruby mechanism (open classes, `Prism`, `instance_exec`, Rails). The *concept*, if any, is mapped in the translation guide, and the mechanism is not ported. |

## 1. Vocabulary

| Term | Meaning |
|---|---|
| **Squished unit** | One declaration that owns a purpose, an output schema, routing, policy, and an optional implementation. In Ruby, a class that does `include Squishling`. |
| **Squished method** | An entry point of a unit: `call` by default, or any method declared with `squish :name`. A unit can have several. |
| **Call** | One invocation of a squished method. It has a `call_id`, and it ends with a typed result or an error. |
| **Hardened path** | The code you wrote for a method, with no model call. A call takes it when no `squish_when` guard routes the call to the LLM, and the method has an implementation that doesn't hand off. "Hardened" means written as code, not proven robust. It never includes `squish_fallback`. Defined once in [routing](../routing.md#hardening-a-path). |
| **LLM path** | The call's inputs go to a model through an adapter. |
| **Result** | The validated, typed value both paths return. For an object schema it is a `Data` class (nested objects are nested `Data`) that also answers `squished?`. For a non-object schema it is a bare JSON value. |
| **Step** | One attempt-bearing entry of an escalation: `{ model:, attempts:, ... }`. |
| **Stage** | Consecutive identical steps (one model's attempts). |
| **Escalation** | The ordered list of steps a call works through. A plain `model:` is an escalation of one step with one attempt. |
| **Harness** | The strategy that decides how a call uses its escalation: `:escalation`, `:squishsum`, `:judged_squishsum`, or custom. |
| **Adapter** | The only code that talks to a provider. It makes one completion per request and classifies provider failures. |
| **Run** | One call's execution context, with the primitives harnesses are written against. |
| **Definition** | The resolved, layered settings of one squished method (`Definition`, `Layering#overlay`). |
| **Outer-loop agent** | An optional observer around every provider request (for example the Coolhand agent). |
| **Squawk** | The opt-in hook that receives each attempt's raw output. |

## 2. The canonical scenario

Every port's spec re-expresses this scenario, so the forms can be compared side by side. It is shown at two stages of
the *hardening* workflow (F-ROUTE-08).

**Stage A: zero code.** Declare what you want. Every call goes to the LLM, because there is no implementation.

```ruby
class TicketTriager
  include Squishling

  squishling escalation: [{ model: "claude-haiku-4-5", attempts: 2 }, "claude-sonnet-5-5"],
             params: { temperature: 0 },
             max_total_output_tokens: 25_000

  purpose "Assign a priority and a team to a support ticket."
  squish_context :customer_tier                       # instance state sent with the arguments

  output_schema do
    string :priority, enum: %w[low medium high]
    string :team
    optional(:note, description: "Anything unusual, or null.") { string }
  end

  squish_validate do |result, **|
    "enterprise tickets are never low" if customer_tier == "enterprise" && result.priority == "low"
  end

  squish_fallback { |error, **| { priority: "medium", team: "support", note: nil } }

  def initialize(customer_tier:) = @customer_tier = customer_tier
  attr_reader :customer_tier
end

r = TicketTriager.new(customer_tier: "enterprise").call(ticket_text: "Checkout is down")
r.priority    # => "high"   (a String from the enum)
r.squished?   # => true
```

**Stage B: hardened.** The common shape got code. Only the rest still goes to the LLM, and callers did not change.

```ruby
class TicketTriager
  # ... everything above, plus:
  squish_when { |ticket_text:, **| !ROUTINE.match?(ticket_text) }

  def call(ticket_text:)
    result(priority: "low", team: "support", note: nil)   # routine tickets, in Ruby
  end
end
```

**Handoff variant.** The implementation runs first and gives up on what it can't parse (F-ROUTE-03):

```ruby
def call(vendor:, document:)
  invoice = VendorFormats.fetch(vendor).parse(document)
  result(invoice_number: invoice.number, total: invoice.total)
rescue VendorFormats::ParseError => e
  squish!(append_to_purpose: "The parser failed; the error is in the context.", context: { parse_error: e })
end
```

## 3. Declaration surface (F-DECL)

| ID | Capability | Ruby form | Tier |
|---|---|---|---|
| F-DECL-01 | A unit declaration. One construct owns the purpose, schema, routing, and policy. | `include Squishling` in a class | Core |
| F-DECL-02 | `purpose`: the system prompt. A String, or a callable evaluated against the instance on each call. It is required for the LLM path. | `purpose "..."` or `purpose { ... }` | Core |
| F-DECL-03 | `output_schema`: the result's shape. A schema DSL block, a prebuilt schema class, or a raw JSON Schema Hash. It is required for the LLM path. | `output_schema do ... end` | Core |
| F-DECL-04 | Default entry point `call`, and the class-level shorthand `Klass.call(...)` = `new.call(...)`. | `def call(**inputs)` | Core |
| F-DECL-05 | Further entry points, each with its own purpose, schema, and every other per-method setting. | `squish :triage, purpose:, output_schema:, model:, escalation:, provider:, params:, cache:, code_fence:, harness:, when:, fallback:, validate:, sanitize:, squawk:, squawk_on:, append_to_purpose:, max_total_output_tokens:, max_total_input_tokens:, apprentice_mode:, call_id: do ... end` | Core (the basic keys), Extended (the rest) |
| F-DECL-06 | `squish_context`: names of instance state sent under `"context"` with the arguments. Only named state leaves the process (INV-16). | `squish_context :customer_tier` | Core |
| F-DECL-07 | Class-level settings in one call. | `squishling model:, escalation:, provider:, params:, cache:, code_fence:, harness:, purpose:, append_to_purpose:, output_schema:, squawk:, squawk_on:, max_total_output_tokens:, max_total_input_tokens:, apprentice_mode:, call_id:` | Core (the basic keys), Extended (the rest) |
| F-DECL-08 | Inheritance. A subclass inherits every declaration and overrides per the layering rules (F-LAYER). Overridden methods are routed the same way, and an override that calls `super` is one call. | class inheritance | Core |
| F-DECL-09 | `append_to_purpose`: text sections appended to the prompt after the purpose, as Strings or callables. `false` drops inherited ones. Sections are added down the chain: class, subclass, method, `squish!`. | `append_to_purpose "...", -> { ... }` | Extended |
| F-DECL-10 | The source of the unit's own code appended to the prompt (a class, a module, or a method). It is parsed with Prism. | `append_to_purpose self` | Extended (the concept), **Ruby-only** (the mechanism) |
| F-DECL-11 | Building a result from the hardened path. The returned value is validated and typed (INV-04). | `result(...)` / `squishling_result(...)`, or return a Hash | Core |
| F-DECL-12 | Collision detection when mixing the DSL into an existing class. `result` is skipped if taken. | `Collisions` | **Ruby-only** (INV-19 states the concept) |

## 4. Routing (F-ROUTE)

A call runs the LLM path when any trigger below applies. Otherwise the implementation runs, and its return is validated
and typed like LLM output.

| ID | Trigger / rule | Ruby form | Tier |
|---|---|---|---|
| F-ROUTE-01 | **Guards.** A guard is called with the method's inputs as keywords and evaluated against the instance. Truthy sends the call to the LLM. Guards are decided *before* the implementation runs. They stack within a class (declaration order, the first truthy one routes the call), and `squish_when false` or `when: false` clears them. Built-in guards read one named input and fail closed: `Guards.unrecognized_lines`, `unknown_keys`, `violates`, `unexpected_type`. | `squish_when { \|x:, **\| ... }`, `squish_when Guards.violates(:x, allowed: ...)`, `squish :m, when:` | Core |
| F-ROUTE-02 | **No implementation.** The method isn't defined, or its own body raises `NotImplementedError`. Only a raise directly in the method body counts. One from a helper is a bug that propagates. | `raise NotImplementedError` | Core |
| F-ROUTE-03 | **Handoff.** `squish!` inside a squished method sends *this call* to the LLM with per-call overrides (F-LAYER-05) and returns the typed result. It works anywhere beneath a squished method on the same object, and raises `Squishling::Error` elsewhere or from a fallback. | `squish!(context:, append_to_purpose:, purpose:, model:, escalation:, provider:, params:, cache:, harness:, max_total_*:)` | Core |
| F-ROUTE-04 | **Declared rescue.** When the implementation raises a declared `StandardError` class, the call is handed off as if by `squish!` with the error as context (default key `error`, `as:` renames it). The first match wins, and a subclass's declarations come before its parent's. Squishling's own errors, `NotImplementedError`, and non-`StandardError` classes are refused at declaration. | `squish_rescue Klass, as:, **squish_options` | Extended |
| F-ROUTE-05 | **Inner calls.** Each call is routed on its own. A call from the method's own `squish_when`, `squish_fallback`, or a purpose callable is not routed again (it runs the implementation). A recursive call is routed independently. A subclass override calling `super` is one call. | `Router.nested?` | Core |
| F-ROUTE-06 | **Hardened returns are validated.** Whatever the implementation returns (a Hash, `nil`, a String, another schema's result) is validated against the schema and typed. A mismatch raises `InvalidOutputError`. | | Core |
| F-ROUTE-07 | **Provenance.** The result answers `squished?`: true when the LLM produced it, false for the implementation and for a `squish_fallback`. | `result.squished?` | Core |
| F-ROUTE-08 | **The hardening workflow.** (1) Ship purpose and schema with no implementation. (2) Watch which inputs carry the volume, using `squished?`. (3) Write code for those and narrow `squish_when`. Callers never change, because both paths return the same type. | | Core (a design goal) |

## 5. Layering and inheritance (F-LAYER)

Settings resolve across levels. The levels, most specific first:

1. per call: `squish!(...)` or a `squish_rescue`'s options
2. per method: `squish :name, ...`
3. per class: `squishling ...` (subclass before parent)
4. the global config: `Squishling.configure`
5. the adapter's own default (the model only)

| ID | Rule | Tier |
|---|---|---|
| F-LAYER-01 | **model / escalation is replaced, not merged.** The first level that declares one supplies the whole thing. Declaring both `model:` and `escalation:` in one declaration, or a list as `model:`, is a `ConfigurationError`. | Core |
| F-LAYER-02 | **`params` merge key by key** across levels and per step. `nil` for a key unsets an inherited value. Reserved keys are refused (INV-18). | Core |
| F-LAYER-03 | **A provider is paired with the model declared at the same level.** A model never inherits a provider meant for another model. `provider:` with no model beside it is a `ConfigurationError`. | Extended |
| F-LAYER-04 | **Per-setting resolution.** Harness, cache and `code_fence`: the first level that declares one wins, and options are not merged. Token budgets: limit by limit, and `false` lifts one. `squawk` and `squawk_on`: each resolves on its own, method then class then config. `apprentice_mode`: the method's Hash merges key by key over the class's, `false` turns it off, and a method-level Hash turns it on even when the class has none. `call_id`: method over class, and `false` turns an inherited one off. Sanitizers: all levels run (F-INPUT-03). | Core / Extended |
| F-LAYER-05 | **Per-call overrides cannot change the contract.** `squish!` may override purpose, appended sections, context, model/escalation/provider, params, cache, harness, and budgets. It cannot override the output schema, `squish_when`, `squish_fallback`, `squish_validate`, or the sanitizers. | Core |
| F-LAYER-06 | **Inheritance list.** A subclass inherits the model/escalation and provider as a pair, harness, params (merged), cache, budgets, purpose, schema, guards (the nearest class that declares any replaces its parent's whole set), context names, validator, fallback, every `squish_rescue`, `apprentice_mode:`, `call_id:`, and every `squish` declaration. `append_to_purpose` sections are *added to*. | Core |

## 6. Models and escalation (F-MODEL)

A step is a model name, or a Hash with these keys.

| ID | Key / rule | Default | Tier |
|---|---|---|---|
| F-MODEL-01 | `model:` alone is one attempt. `escalation:` is an ordered list of steps. There is no separate retry count: **the escalation decides attempts** (INV-06). | | Core |
| F-MODEL-02 | `attempts:`: how many attempts this step gets before the next. | `1` | Core |
| F-MODEL-03 | `priority:`: an Integer ordering the steps (lowest first). Give every step one, or none. Ties form a tier. `order:` is the deprecated name. | position | Extended |
| F-MODEL-04 | **Rotation.** Steps tied on priority take turns going first, counted per class and method (and shared across threads, not processes). The tier's other models are tried before the next priority. `rotate: false` pins the tier's order. | `true` | Extended |
| F-MODEL-05 | `include_when:`: a callable (the inputs as keywords, on the instance) that leaves the step out of a call when falsy. It is applied before rotation. A call left with no steps raises `ConfigurationError`. | always | Extended |
| F-MODEL-06 | `provider:`: names the provider for models an adapter can't look up. Its meaning is the adapter's. | the level's | Extended |
| F-MODEL-07 | `adapter:`: a name from `config.adapters` that makes this step's requests, so one escalation can mix adapters. An unknown name is a `ConfigurationError` when a call starts. | the default adapter | Extended |
| F-MODEL-08 | `params:`: generation params for this step (`temperature`, `max_output_tokens`, `thinking`, and provider-specific keys). | `{}` | Core |
| F-MODEL-09 | `cache:`: prompt caching for this step: `:system`, `true`, `false`, or a Hash with `scope:` and provider options. It replaces the level's value. | the level's | Extended |
| F-MODEL-10 | `forward_rejected:`: whether the next step is shown this step's rejected output (capped at 4,000 characters) and its errors. | `true` | Extended |
| F-MODEL-11 | `retry_temperature:`: a temperature applied to this step's same-chat retries, not its first attempt. | none | Extended |
| F-MODEL-12 | **Conversation semantics.** Consecutive attempts of the same step share one chat, and the model is told what was wrong. A different step starts a fresh chat with the original input plus the previous rejected output and its errors. A retry that returns exactly the reply it was just rejected for (`repeated`) skips the step's remaining attempts. A `RateLimitError` skips them too. | | Core |
| F-MODEL-13 | **Default model chain.** `config.default_escalation` or `default_model` (setting one clears the other), then the adapter's default model. | | Core |
| F-MODEL-14 | `code_fence:`: whether a reply in a markdown code fence is accepted, for this step (`true` or `false`; default `false`, so a fenced reply is invalid output, retried or escalated like any other). `true` accepts exactly one wrapper: optional whitespace, a line of three backticks with an optional `json`, the JSON, a line of three backticks, optional whitespace; text around it, another tag, or a second fence stays invalid. Declared per step, method, class (inherited) or with `config.default_code_fence`, the most specific level winning. An accepted fence is a debug log line (no content) and `squawk` metadata `code_fence: true`. | the level's | Extended |

## 7. Harnesses (F-HARN)

| ID | Capability | Tier |
|---|---|---|
| F-HARN-01 | `:escalation` (default): tries each attempt in order until one passes the schema and `squish_validate`. | Core |
| F-HARN-02 | `:squishsum`: asks the escalation's first stage twice, concurrently, each sample in its own chat. Identical outputs are accepted, and differing ones raise `DisagreementError`. Each sample is retried per its step's `attempts`. | Extended |
| F-HARN-03 | `:judged_squishsum`: when the two samples differ, a **chat judge** returns `{ verdict: a \| b \| neither, reason }`. The judge is the `judge:` step, else the escalation's next stage. A judge is sent the purpose, the call's full input, and both candidates, uncapped, with no opt-out. `judge_instructions:` replaces the default judge prompt. | Extended |
| F-HARN-04 | A `type: :judgment` judge (a System One model returning calibrated probabilities). It needs an adapter with `judgments?`, and the pick must reach `min_confidence:` (default 0.8). | Extended (adapter-specific) |
| F-HARN-05 | `compare:`: a callable over the two typed results and the inputs, on the instance. Truthy means the samples agree. | Extended |
| F-HARN-06 | **Custom harnesses.** A class registered by name, written against `Run` primitives: `receiver`, `inputs`, `label`, `steps`, `stages`, `stage`, `escalate`, `samples`, `judge`, `agree?`, `log`. It declares typed options, validated at declaration. It must return a result its `Run` produced. | Extended |
| F-HARN-07 | **Harness registry.** Global and mutex-guarded. A harness is looked up when declared, and the built-in names cannot be replaced. | Extended |
| F-HARN-08 | **Harness failures add no second rescue path** (INV-23). They surface as `InvalidOutputError` (`DisagreementError`, `BudgetExhaustedError`) or `LLMError`. | Core (applies to every harness) |

## 8. Schemas and typed results (F-SCHEMA)

| ID | Capability | Tier |
|---|---|---|
| F-SCHEMA-01 | **Field types.** `string`, `number`, `integer`, `boolean`, `array` (`of:` or a block), `object`, `tuple` (typed `prefixItems`, optional `of:` for the rest), and `enum:`. Constraints are `min_length`, `pattern`, `minimum`, `min_items`, and so on. Standard `format`s the validator knows (such as `date-time`, `date`, `uuid`, `uri`) are asserted locally (json_schemer asserts formats by default), and a port that cannot assert a format must say so as a deviation. There is no set type and no `uniqueItems`: a port refuses a set-typed member in a result (use a list). A set is still accepted as an *input* and sent as an array. | Core |
| F-SCHEMA-02 | **Strict only** (INV-01). Every key of every object is required, and `additionalProperties` is false. `strict: false` is refused. A raw schema that isn't strict raises `ConfigurationError`, naming JSON paths and never values. | Core |
| F-SCHEMA-03 | **Optional = nullable.** `optional(:f) { string }` produces `anyOf: [<schema>, {type: "null"}]`. The key stays required, and its value may be `null`. A non-optional field can't be `null`. | Core |
| F-SCHEMA-04 | **Typed results.** An object schema produces an immutable record class, with nested records for nested objects, array items, and the first positions of a tuple. It answers `[]`, `to_h`, and `squished?`. A non-object schema yields a bare JSON value. A union with several non-null branches yields plain hashes in Ruby (typed ports type it, see F-SCHEMA-12). | Core |
| F-SCHEMA-05 | **Reserved member names.** A property that would shadow a method the result depends on is a `ConfigurationError` when the schema is built. Examples are `class`, `hash`, `to_h`, and `squished?`. | Core (concept), the list is **Ruby-only** |
| F-SCHEMA-06 | **Integer coercion.** An integral float (`3.0`, `1e3`) is valid for `integer` and becomes `3` on both paths. `3.5` is invalid. `number` keeps what it was given. | Core |
| F-SCHEMA-07 | **Descriptions.** Every field type and `optional` takes `description:`, sent to the provider as guidance and never enforced. Per-field guidance belongs here, not in the purpose. | Core |
| F-SCHEMA-08 | **Conditionals.** `given(field: value) { ... }` (`if/then/else`) and `dependent` (`dependentRequired`/`dependentSchemas`) are enforced locally and **never sent** to the provider (`Schema::LOCAL_ONLY_KEYWORDS`). | Extended |
| F-SCHEMA-09 | **`pattern` is ECMA-262.** `^` and `$` anchor the whole string. Ruby-only regexp syntax is a `ConfigurationError` naming the schema path when the schema is built. | Core |
| F-SCHEMA-10 | **Raw JSON Schema** as a Hash. `$ref`s must resolve inside the schema (a remote URI is never fetched). Self-referential aliases are refused, and recursion through `properties` or `items` is fine. Every object with `properties` must say `type: "object"`. | Extended |
| F-SCHEMA-11 | **Field rules at the field.** See F-VALID-02. | Core |
| F-SCHEMA-12 | **Union discriminator (typed ports).** A union of two or more object branches is `anyOf` of strict objects. A port that types its union (a sealed type, an abstract record, a tagged model) needs to know which branch the model chose, so **every branch carries one required string property named `type`** whose schema is the one-value enum `{"type":"string","enum":["<branch>"]}`. The value is the branch's name in `snake_case` unless the author gives it an explicit wire name. Where branches are generated types (Java, C#) the port adds and removes the property in its codec, and where they are declared models (Python, TypeScript) the author declares it, and the port checks it. Every branch must have it, the values must be distinct, and a branch with its own member named `type` is a `ConfigurationError` that says to rename that member's wire name. A union of scalars, or of one object and `null`, needs none. Ruby is unchanged: it returns plain hashes with no injected property, and a Ruby author who writes the same `type` enum into each branch gets the same wire schema. | Core (typed ports), Ruby unchanged |
| F-SCHEMA-13 | **Non-object roots are wrapped on the wire (ports).** Providers require an object at the root of a strict schema. When a squished method's result schema is not an object (a boolean, string, number, array, or a union), the engine, never the adapter, sends `{"type":"object","properties":{"value":<declared schema>},"required":["value"],"additionalProperties":false}`, validates the reply, and unwraps `value` before returning the bare result. The declared schema inside is held to INV-01 like any other, and error paths are reported against the declared schema, with no `/value` prefix. Adapters therefore always receive an object root. Ruby sends a non-object root as declared, so aligning Ruby is a separate decision. | Core (ports), Ruby unchanged |

## 9. Output validation (F-VALID)

| ID | Capability | Tier |
|---|---|---|
| F-VALID-01 | `squish_validate`: it runs on schema-valid LLM output only. It gets the typed result and the inputs as keywords, on the instance. It returns `nil`, `true`, `""`, `[]` to accept, or a message or list of messages to reject. `false` rejects with a generic message. The messages are sent back to the model on the next attempt. It does **not** run on deterministic or fallback returns. | Core |
| F-VALID-02 | Field `validate:`: a callable on a *top-level* field, given the value and the inputs, returning what F-VALID-01 accepts. It runs after the schema check and before `squish_validate`. A null `optional` field isn't checked. If the rule responds to `description`, that text is appended to the field's description. Every failing field is reported together, each message prefixed with the field name. | Core |
| F-VALID-03 | **Message hygiene.** Validator messages must not contain the model's value. Their `source` is `:validator`, and they are never flagged `model_derived?`. | Core |
| F-VALID-04 | An exception raised inside any user callable propagates unwrapped (INV-08). | Core |

## 10. Failures, errors, and budgets (F-FAIL)

### Error taxonomy (INV-08)

```
Squishling::Error
├── ConfigurationError            setup mistake; never retried, escalated, or given to a fallback
│   ├── RequestRejectedError      provider 400 / other 4xx   (provider_status, provider_code)
│   ├── VerificationError         (report, problems)
│   └── Adapter::MissingGemError  (the adapter's dependency is missing)
├── InputRejectedError            an input refused before any request   (rejections: path + message)
├── InvalidOutputError            output invalid after every attempt     (errors, error_details, raw, attempts,
│   │                              models, finish_reason, truncated?)
│   ├── DisagreementError         (candidates, verdict, reason)
│   └── BudgetExhaustedError      (limit, max, used)
└── LLMError                      provider/transport failure after the adapter's retries
    └── RateLimitError            HTTP 429  (retry_after seconds, or nil)
```

| ID | Failure → what Squishling does | Tier |
|---|---|---|
| F-FAIL-01 | **The taxonomy above.** Everything Squishling raises inherits `Squishling::Error`, except the test-support errors (INV-25). | Core |
| F-FAIL-02 | **5xx, timeout, connection:** the adapter retries first, then the call moves to the next attempt in a fresh chat. On the last attempt it raises `LLMError`. | Core |
| F-FAIL-03 | **429:** the adapter retries first. Then the *rest of the step's attempts are skipped*, and the call moves to the next step. With no next step it raises `RateLimitError` (or goes to the fallback). A sample raises it at once. A judge skips the rest of its step's attempts like an escalation step does, and raises only when it has no next judge step. Squishling never sleeps, and `retry_after` is the caller's. | Core |
| F-FAIL-04 | **Bad credentials, billing, unknown model/endpoint (401/402/403/404/3xx), a file type the model can't take:** `ConfigurationError`. It is never escalated and never given to the fallback. | Core |
| F-FAIL-05 | **Provider rejects the request (400, 409, 422, ...):** `RequestRejectedError`. It carries `provider_status` and `provider_code` only when they are plain tokens. A rejected request that reports an overlong prompt is an `LLMError` instead (a bigger model may take it). | Core |
| F-FAIL-06 | **Empty or `nil` reply, malformed JSON, schema mismatch, a failing validator:** the call moves to the next attempt with the errors, then raises `InvalidOutputError`. JSON wrapped in a code fence is invalid output too, unless `code_fence: true` accepts that one wrapper (F-MODEL-14). | Core |
| F-FAIL-07 | **Fallback.** `squish_fallback { \|error, **inputs\| ... }` (per method: `fallback:`) receives `InvalidOutputError` (`DisagreementError` and `BudgetExhaustedError` included) and `LLMError` (`RateLimitError` too). Its return is validated and typed, with `squished?` false. Re-raising propagates the error. It never receives `ConfigurationError` or `InputRejectedError`, and it cannot call `squish!`. It is the **only** fallback (INV-23). | Core |
| F-FAIL-08 | **Token budget.** `max_total_output_tokens` and `max_total_input_tokens` are checked *before* each request, against the tokens tallied from the call's earlier responses. They raise `BudgetExhaustedError` (an `InvalidOutputError`). The first request always runs, and a request in flight is never cut short (INV-07). Cache reads aren't counted unless `budget_counts_cache_reads`. | Core |
| F-FAIL-09 | **No model output in messages.** Error messages and logs carry parse positions and schema paths, never the response. The only model-derived entries are `:schema` details that name an extra key the model chose, and they are flagged `model_derived?`. At most the first 20 errors are listed. See INV-09 and INV-27. | Core |
| F-FAIL-10 | **`error_details`.** Each message is tagged with a `source` (`:schema`, `:validator`, `:parse`, `:squishling`), so a sink can escape what needs it. | Core |
| F-FAIL-11 | **`cause`.** Only adapters set it. A provider exception that carries a response body goes there only as a sanitized stand-in (`Adapter::ProviderFailure`: class, HTTP status, backtrace). `keep_cause: true` opts into the original. | Core |
| F-FAIL-12 | **`finish_reason`.** The provider's stop reason, as a Symbol (`:stop`, `:max_tokens`, `:content_filter`, ...). `truncated?` is true for `:max_tokens`. | Core |
| F-FAIL-13 | **Disagreement.** Two valid samples that differ, with no judge or a judge that rejects both, raise `DisagreementError` carrying the typed `candidates`. | Extended |

## 11. Inputs (F-INPUT)

| ID | Capability | Tier |
|---|---|---|
| F-INPUT-01 | **Arguments go as JSON.** The method's arguments, mapped to their parameter names, are sent under `"arguments"`. Plain data only: JSON primitives, `Time`/`Date`, containers, `Struct`/`Data`/`OpenStruct`, `Set`, exceptions (class and message), and a `Image`/`Document`. Any other object raises `ConfigurationError` naming its class, unless it defines `to_squishling`, which wins over everything except `String`, `Image`, and `Document`. An input nested about 100 levels deep is an `InputRejectedError`. | Core |
| F-INPUT-02 | **One pipeline: normalize, sanitize, serialize** (INV-14). It is built on the caller's thread. Every refusal is one `InputRejectedError` listing each problem by path. | Core (normalize, serialize), Extended (sanitize) |
| F-INPUT-03 | `squish_sanitize`: a callable offered every node (`value:`, `path:`, `reject:`), parents first. Its return value replaces the node. Levels compose and none can be switched off: config, then each class in the chain, then the method. It never covers keys, the purpose, or the hardened path: `squish_when`, the implementation, and `squish_fallback` get the input as it was passed. | Extended |
| F-INPUT-04 | **Files.** Recognized by duck typing (ActiveStorage blob, upload, IO, `Pathname`, a binary String with a known signature, an image `URI`). They are read as `Image`, `Document` (PDF), or text, and sent as `{attached_image: N}` / `{attached_document: N}` placeholders plus content parts. An adapter sends only the media types it declares. | Extended |
| F-INPUT-05 | **Limits.** `max_files` (20), `max_file_bytes` (20 MB), `max_total_file_bytes` (100 MB). Sizes are checked before reading when known. A text String is never read as a file. | Extended |
| F-INPUT-06 | **Only named context leaves** (INV-16): arguments, `squish_context` values, a `squish!` call's `context:`, and explicitly appended source. Instance variables are never dumped. | Core |

## 12. Observability (F-OBS)

| ID | Capability | Tier |
|---|---|---|
| F-OBS-01 | **`squawk`.** An opt-in callable `(output:, metadata:, error:)` run after every LLM attempt, accepted or rejected. `output` is the raw response, or `nil`. `error` is `nil` for an accepted attempt. Metadata keys include `label`, `attempt`, `attempts`, `final`, `repeated`, `model`, `provider`, `params`, `input`, `usage`, `finish_reason`, `role`, `sample`, `stopped`, `call_id`, `apprentice`, and the experiment tags. It receives only the keywords it declares. It runs inline, and its exceptions propagate. | Core |
| F-OBS-02 | **`squawk_on`**: `:all`, `:rejections`, `:retries`, `:final`, or a list (any one holding runs the hook). Resolves independently of the hook. | Core |
| F-OBS-03 | **Stopped-call report** (INV-13). A budget or disagreement stop sends one final report (`stopped:`, `final: true`, no output), whatever `squawk_on` says. | Core |
| F-OBS-04 | **Call ids** (INV-12). Each call has a UUID `call_id`, and each request `"<call_id>.<n>"`. The caller can supply one (`with_call_id`, or a `call_id:` declaration naming an input). | Core (generated), Extended (supplied) |
| F-OBS-05 | **Outer-loop agent.** `around(call)` wraps each provider request (the `Call` holds metadata and no input or output, and `Usage` holds token counts). Optional hooks, each called only when defined: `report`, `invalid_output`, `apprentice`, `outcome`, `experiment`, `experiment_ended`, `experiment_running?`. | Extended |
| F-OBS-06 | **Logger.** Debug lines when a call routes to the LLM, and warnings on escalation and fallback. Never the raw response. | Core |
| F-OBS-07 | **Usage.** Token counts per request: `input_tokens`, `output_tokens`, and optionally `cache_read_tokens`, `cache_write_tokens`, `thinking_tokens`. | Core |

## 13. Apprentice mode, experiments, adapters, config, testing, verification

### Apprentice mode (F-APPR) and experiments (F-EXP)

| ID | Capability | Tier |
|---|---|---|
| F-APPR-01 | `apprentice_mode: true \| false \| { when:, compare:, key:, report:, report_baseline_output:, goal: }`. The caller always gets the hardened result (INV-10). On the calls `when:` picks, the same inputs also run down the LLM path, and the two typed results are compared and reported. Shadow-run failures go to the report hook's `error:`, never to the caller. | Extended |
| F-APPR-02 | `key:` classifies the disagreement into an `outcome`: `:same`, `:both_empty`, `:baseline_only`, `:apprentice_only`, `:different`, or `:apprentice_error`. | Extended |
| F-APPR-03 | Runners: `:inline`, `:thread` (a bounded pool), or a callable. A non-inline runner takes a copy of the inputs and the hardened result. `Apprentice.drain` waits for pending runs. | Extended |
| F-APPR-04 | `Squishling.record_outcome(chosen:, request_id:|call_id:, apprentice:, person:)` reports what a person did with an apprentice call. | Extended |
| F-EXP-01 | `squish_experiment name, on:, goal: do hypothesis ...; window ...; split_by ...; challenger traffic_percent:, ...changes end`. It has exactly one challenger. A method uses an experiment or apprentice mode, never both. | Extended |
| F-EXP-02 | **Assignment.** The arm is chosen by hashing the experiment key and the unit (`split_by`, else the call id) into 10,000 buckets: `bucket = uint32_big_endian(first 4 bytes of SHA-256("<key>\n<unit>")) mod 10000`, where `<unit>` is the unit's text form. The challenger takes buckets below `round(traffic_percent * 100)`. It is deterministic, with no stored state, and a ramp only moves units onto the challenger. The **fingerprint** of a treatment is the first 12 hex characters of `SHA-256(JSON(plain(settings)))`, where `plain` turns Hashes, Arrays, scalars, names of classes and symbols into plain JSON data. A callable counts by where it is defined (`file:line`), which is **not portable across languages**, so fingerprints match across ports only for declarative settings. | Extended |
| F-EXP-03 | **What the challenger can change.** Model, escalation, provider, adapter, params, harness, purpose, `append_to_purpose`, cache, budgets, `squish:`, `implementation:`, `revert_on:`, `arguments:` (argument transforms), and `output_schema_override` (a field's rules, never its type). It cannot change fields, `squish_validate`, `squish_fallback`, `squish_when`, `squawk`, `call_id:`, or the sanitizers (INV-11). | Extended |
| F-EXP-04 | **Revert.** A failing challenger reverts to the champion on `InvalidOutputError`, `LLMError`, a declared `revert_on:` error, or a refused transformed input. It never runs `squish_fallback`. | Extended |
| F-EXP-05 | **Lifecycle.** The window's start and end, `experiment_ended` notice, `experiment_running?` early-stop, and a kill switch (`config.experiments_enabled`). | Extended |

### Adapters (F-ADAPT)

| ID | Capability | Tier |
|---|---|---|
| F-ADAPT-01 | **Contract.** `complete(request) -> response`, stateless and thread-safe. The `Request` holds the label, model, provider, instructions, messages, strict schema, params, cache, and adapter name. The `Response` holds the content (a String or parsed object), model, token counts, and finish reason. Optional hooks: `available?`, `judgments?`, `judge`, `images?`, `media_types`, `capture_context`, `with_context`. | Core |
| F-ADAPT-02 | **Classification** (INV-03). The adapter maps a provider failure to `LLMError` / `RateLimitError` / `ConfigurationError` / `RequestRejectedError`. A shared status mapping exists: 429 is rate limit; 408, 413 and 5xx are LLMError; 401, 402, 403, 404 and 3xx are ConfigurationError; any other 4xx is RequestRejectedError. The overlong-prompt decision is the adapter's hook. | Core |
| F-ADAPT-03 | **Registry.** `register_adapter(name, class)`. A built-in and a custom adapter share one registry, with no private path. | Core |
| F-ADAPT-04 | **Candidates.** `config.adapter` may be a list: the first entry that is registered, has its dependency, and is `available?` is used. When none is usable, the call raises `ConfigurationError` naming the skipped ones (never their options). | Extended |
| F-ADAPT-05 | **`SQUISHLING_ADAPTER`** environment override, read at resolution and never at load. | Extended |
| F-ADAPT-06 | **Credentials in a `Secret`.** An adapter keeps keys and key-bearing headers in a wrapper that no serializer can write out. | Core |
| F-ADAPT-07 | **OpenAI-compatible adapter, in the core package of every port.** It uses only the platform HTTP client, so it adds no dependency, and it reaches OpenAI, Ollama, vLLM, LM Studio, Together, Groq, and any server that speaks Chat Completions. It refuses plain `http` to a non-loopback host unless `allow_insecure_http:`, caps the response (`max_response_bytes`, `total_timeout`), and refuses a compressed response. | Core |
| F-ADAPT-08 | **Ecosystem adapter** (RubyLLM in Ruby): a thin wrapper over the ecosystem's existing client, in a separate, optional package. Each port names its adapters in its spec (see the adapter policy in the translation guide, section 7). | Core (one per language) |

### Configuration (F-CONF)

| ID | Capability | Tier |
|---|---|---|
| F-CONF-01 | `Squishling.configure { \|c\| ... }`, `config`, `reset_config!`. Options: `adapter`, `adapters`, `default_model`, `default_escalation`, `default_provider`, `default_params`, `default_cache`, `default_code_fence`, `default_harness`, `default_max_total_*_tokens`, `budget_counts_cache_reads`, `squawk`, `squawk_on`, `outer_loop_agent`, `apprentice_*`, `experiments_enabled`, `sanitizer`, `max_files`, `max_file_bytes`, `max_total_file_bytes`, `logger`. | Core (the basic ones), Extended (the rest) |
| F-CONF-02 | **Kill switches:** `apprentice_enabled` and `experiments_enabled`. | Extended |

### Testing (F-TEST) and verification (F-VERIFY)

| ID | Capability | Tier |
|---|---|---|
| F-TEST-01 | **Scripted adapter.** It is a real `Adapter::Base` installed through `config.adapter`, and it records every request. Replies are a Hash, a String, `nil`, an exception, a `Reply` (with model and usage), or `fail(intent)`. Rules are selected by step, model, provider, adapter, attempt, sample, judge, apprentice, or arm. An unscripted request raises `UnscriptedRequestError` (not a `Squishling::Error`). | Core |
| F-TEST-02 | **Failures by intent.** `:server_error`, `:overloaded`, `:timeout`, `:context_length` give `LLMError`. `:rate_limit` (with `retry_after`) gives `RateLimitError`. `:bad_request`, `:unauthorized`, `:forbidden` give `ConfigurationError`. | Core |
| F-TEST-03 | **Inspection.** `requests` carry arguments, context, images, system prompt, schema, step, role, sample, attempt, conversation, errors, and forwarded output. Also `conversations` and `requests_for`. | Core |
| F-TEST-04 | **Assertions and guards.** `assert_no_llm_call`, `assert_llm_calls`, and `forbid_provider_calls!` for a whole suite. | Core |
| F-TEST-05 | **Stand-ins for callers.** `stub_squishling_result` builds a real schema-validated typed result. `stub_squishling_error` raises the real error class. | Core |
| F-TEST-06 | **Offline helpers.** `squishling_validate`, `squishling_fallback_for`, `squishling_preview` (the prompt and schema, with no request), `valid_reply_for`, `invalid_reply_for`. | Core |
| F-TEST-07 | Apprentice and experiment helpers (`with_apprentice`, `capture_apprentice`, `with_challenger`, `with_champion`, `script.apprentice`, `step(arm:)`). | Extended |
| F-VERIFY-01 | `Squishling.verify` / `verify!` / `squished_classes`. It checks every unit with no request: schemas build and are strict, resolved settings, callable keywords, harnesses registered, adapters buildable. It collects every problem. | Core |
| F-VERIFY-02 | CI hooks: a rake task and an RSpec matcher (`be_squishling_valid`). | Core (the concept: a CI-runnable check) |
| F-CONC-01 | **Concurrency.** Routing state is context-local. Only provider requests of `samples` run on worker threads, and every callback (`squish_validate`, `compare:`, procs) runs on the caller's thread. | Core (the rule), Extended (samples) |

## 14. Behavior invariants (INV)

These are the contracts that every port must preserve. They are distilled from the "Design invariants" of
[`AGENTS.md`](../../AGENTS.md), which is the authoritative text. A port's spec must state, for each one, how its design
satisfies it.

| ID | Invariant |
|---|---|
| **INV-01** | **Strict schemas only.** Always request strict structured output, reject `strict: false`, and require every key, with `additionalProperties: false`, everywhere (root, nested, items, `$defs`, union branches, `$ref` targets). "Not provided" is a nullable field. |
| **INV-02** | **Adapters are the only code that talks to a provider.** An adapter is stateless and thread-safe, and it raises only the taxonomy's classes. Squishling owns the conversation, validation, retries, and escalation. No code outside the adapters calls a provider SDK or an HTTP client. Built-in and custom adapters share one registry. |
| **INV-03** | **The adapter classifies a failure, and Squishling manages what follows.** Core never inspects a provider's status, code, or message. It sees only the error classes. |
| **INV-04** | **One result type from both paths.** Hardened returns and fallback returns are validated against the schema and typed exactly like LLM results. |
| **INV-05** | **Validate everything that comes back, locally.** Adapters don't validate, and some providers don't enforce strict mode. Conditional keywords are local-only. `pattern` is ECMA-262, and unsupported syntax is a configuration error when the schema is built. |
| **INV-06** | **The escalation decides attempts.** A level declares `model:` (one attempt) or `escalation:`. There is no separate retry count, and levels are never merged. |
| **INV-07** | **A budget stops a call, never a request.** It is checked before each request, and a request in flight is never cut short. |
| **INV-08** | **Error taxonomy.** Everything Squishling raises inherits one base class. The user's own exceptions are never wrapped or swallowed. |
| **INV-09** | **Model output leaves the process only through** `InvalidOutputError#raw`, the opt-in `squawk` hook, an outer-loop agent's own `report`, an apprentice's opt-in `report:`, and the other channels the user opts into. Error messages and logs carry parse positions and schema paths, never the response. |
| **INV-10** | **Apprentice mode never changes what the caller gets**, and no shadow-run failure reaches the caller. |
| **INV-11** | **An experiment never changes the contract and never fails a call.** A challenger can't change types, fields, validators, or the fallback. Arm assignment is deterministic and stateless. A failing challenger reverts. |
| **INV-12** | **Every request has an id**: `"<call_id>.<n>"`. It goes to outer-loop agents, `squawk`, and reports, never to the provider. |
| **INV-13** | **A stopped call is reported to `squawk` once.** |
| **INV-14** | **Every input passes through one pipeline: normalize, sanitize, serialize.** Every refusal is one `InputRejectedError` listing each problem by path and never a value. |
| **INV-15** | **File bytes leave only to the provider.** `toString`, logs, errors, serializers and `squawk` never carry them. |
| **INV-16** | **Only named context leaves the process.** An object that isn't plain data is a `ConfigurationError` unless it opts in with an explicit conversion hook. |
| **INV-17** | **Prompt caching stops at the system prompt by default**, so a call's own data is never written to the cache. |
| **INV-18** | **Params can't override what Squishling owns** (model, messages, structured-output format, tools, streaming, cache control). A reserved key is a `ConfigurationError`. |
| **INV-19** | **No silent shadowing.** Adding the DSL to a host type must not silently override the host's members. A clash is a `ConfigurationError`, or a deliberate skip where documented. |
| **INV-20** | **Verification makes no request** and runs none of the user's code. |
| **INV-21** | **Thread/async safety.** Routing state is context-local, and shared caches are guarded. Only provider requests run on worker threads, and every callback runs on the caller's thread. |
| **INV-22** | **Outer-loop agents see metadata and usage around the request**, and output only through a `report` they define. |
| **INV-23** | **Harnesses and rescue add no second rescue path.** `squish_fallback` is the only fallback. `squish_rescue` is `squish!` from a rescue, only while the implementation runs. A custom harness must return a result its `Run` produced. |
| **INV-24** | **A `ConfigurationError` is never retried, escalated, or given to a fallback.** `InputRejectedError` is likewise never absorbed. |
| **INV-25** | **Test support is opt-in and framework-free.** It is a real adapter, so it follows the adapter contract. Its errors are not `Squishling::Error`s, so a fallback can't hide them. |
| **INV-26** | **Minimal runtime dependencies.** The core depends on a schema/validation layer and nothing provider-specific. No provider SDK and no HTTP client gem is ever a core dependency. Dev-only dependencies stay out of the package. |
| **INV-27** | **A provider's own message, response body, and API key never go into an error or log.** Credentials live in a `Secret`. |

## 15. Appendix: the wire format

A call is portable across languages, because what leaves the process is fixed.

**System prompt** = the purpose, a blank line, then the input note, then any file notes:

```
<purpose>

<appended sections, each separated by a blank line>

The input is a JSON object. "arguments" holds the values passed to this operation; "context", when
present, holds additional state about the caller. Respond only with JSON matching the required schema.
```

Where a call carries images or documents, the matching line (both, when it carries both kinds) follows:

```
Images are attached to this message. Each {"attached_image": N} value in the input stands for the Nth image.
Documents are attached to this message. Each {"attached_document": N} value in the input stands for the Nth document.
```

**User message** (JSON):

```json
{ "arguments": { "ticket_text": "API is down!" },
  "context":   { "customer_tier": "enterprise" } }
```

- `"arguments"` maps each parameter name to its value. `"context"` is present only when it has entries.
- Names are the names declared by the author. A port that uses another casing in its own source must still emit the
  declared wire name (see the translation guide, P11).

**Structured output request.** The adapter is given `{ name, description, schema, strict: true }`. The schema is the
strict JSON Schema with the local-only keywords removed (F-SCHEMA-08).

**Re-ask and escalation messages.** After a rejected reply, the same chat is sent the validation errors. A new step
starts a fresh chat with the original input, the previous rejected output (at most 4,000 characters), and the errors.

**Judge request.** The system prompt is the judge prompt followed by the operation's purpose. The user message is JSON
with `input`, `output_schema`, and `candidates` `a` and `b`. The expected verdict is
`{ "verdict": "a" | "b" | "neither", "reason": "..." }`.

**Request ids.** `"<call_id>.<n>"`, with `n` counted from 1 in the order requests start.
