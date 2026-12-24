# Testing

`require "squishling/testing"` adds test support: a scripted [adapter](adapters.md) that answers in place of a
provider and records what was sent to it, stand-ins for the callers of squished methods, replies derived from an output
schema, and assertions. It is opt-in (`require "squishling"` doesn't load it), needs no test framework or mocking
library, and works with RSpec (without rspec-mocks), Minitest, and Mocha alike. It makes no network request.

```ruby
# Minitest
include Squishling::Testing::Minitest

# RSpec
RSpec.configure { |config| config.include Squishling::Testing::RSpec }
```

Both give your tests the helpers below and put back, after each test, whatever the helpers changed
(`Squishling::Testing.reset!`). They touch only the adapter, outer-loop agent, and stubs they installed (and only while they
still hold what the helpers set), so the rest of your `Squishling.configure` survives.

The helpers change global state (`Squishling.config` and the stubbed classes), so tests that use them must not run
in parallel threads. That includes `no_llm_call` / `assert_no_llm_call`, which swap the process-wide `config.adapter`
(routing every name in `config.adapters` to the guard too) for the block: a request another thread makes meanwhile is
forbidden too, and may be counted in the block's calls. `unread` / `assert_no_unread_text` do the same for each copy.

## Scripting the model

```ruby
fake = fake_squishling do |llm|
  llm.step("gemini-2.5-flash").reply({ regex: "[bad(" }, { regex: "Run.*" })  # in order; the last one repeats
  llm.step("gemini-2.5-pro").fail(:rate_limit)
  llm.step(:any).reply({ regex: "fallback.*" })                               # anything no rule above claims
end

result = RegexInferrer.call(sample_turns: turns)

assert_equal "Run.*", result.regex
assert_equal 2, fake.requests.size
assert_sent_arguments fake, { sample_turns: turns }       # what left the process
assert_includes fake.requests.last.errors, "regex is not a valid Ruby regex"   # the re-ask carried them
```

A reply that fails a field's [`validate:` rule](schemas.md#rules-for-one-field-validate) is re-asked like one that fails
`squish_validate`: `fake.requests.last.errors` holds the field-prefixed message (`"regex: must be a single line"`).

A reply is one of:

| Reply | The model… |
|---|---|
| a `Hash` | answered with this object |
| a `String` | returned this text (malformed or fenced JSON, truncated output) |
| `nil` | returned nothing (a refusal or a cut-off) |
| `Squishling::Testing::Reply.new(content, model: "m", usage: { input_tokens: 10, output_tokens: 3 })` | answered, and the provider reported this model and these token counts (`squawk`'s `metadata[:usage]`, the outer-loop agent's `Usage`) |
| an `Exception` | made the request raise it |
| `.fail(intent)` | the provider failed: see below |

`reply` takes several, `.fail` adds one, and `.once` makes running out of replies an error instead of repeating the last.

**Provider failures by intent.** You don't need to know which SDK error maps to which Squishling error:

| Intent | Raises |
|---|---|
| `:server_error`, `:overloaded`, `:timeout`, `:context_length` | `LLMError` (the next attempt is tried) |
| `:rate_limit` (with `retry_after:` seconds, e.g. `.fail(:rate_limit, retry_after: 30)`) | `RateLimitError`, an `LLMError` (the next step is tried, not the same model again) |
| `:bad_request`, `:unauthorized`, `:forbidden` | `ConfigurationError` (never retried, never given to a fallback) |

**Selecting what a rule answers.** `step(model)`, `step(provider: :vertexai)`, `step(adapter: :local)`, and `step(:any)`
answer escalation attempts; `attempt: 2` narrows a step rule to one attempt of the escalation. The scripted adapter
answers for every name in `config.adapters`, so `adapter:` selects on the name a step asked for. Rules are matched most
specific first (a sample or the judge, then [`apprentice`](#apprentice-mode) rules, then the rule naming the most of
model, provider, adapter and attempt, then `step(:any)`), and by declaration order within that.
Scripts are keyed by model, so a rotated tier (`priority:`) gets the same answers whichever model goes first. Which
model goes first still depends on how many calls the class has had, so don't assert the order of `fake.models` for a
rotated tier unless the class is new to the test (or pin the tier with `rotate: false`).
A request no rule covers raises `Squishling::Testing::UnscriptedRequestError` naming the squished method; it isn't
a `Squishling::Error`, so `squish_fallback` can't hide it.

### Harnesses

```ruby
fake_squishling do |llm|
  llm.sample("a").reply(valid_reply_for(Triager))
  llm.sample("b").reply(valid_reply_for(Triager, team: "billing"))
  llm.judge.verdict(:a, reason: "a fits")                    # a chat judge
  llm.judge.judgment(:b, confidence: 0.92)                   # a System One judge (type: :judgment, min_confidence:)
  llm.judge.fail_judgment(:timeout)
end
```

Each sample has its own script, so the order its worker thread happens to run in can't change what it gets. The
scripts, the request log, and the conversation tracking are taken under one lock. `DisagreementError#candidates`
and `#verdict` are the real ones; rescue them as you would in production.

## Inspecting what was sent

`fake.requests` is every provider request, in order, as `Squishling::Testing::Request`:

| | |
|---|---|
| `arguments`, `context` | the method's arguments and the `squish_context` / `squish!` context the model was sent |
| `images`, `documents` | the [`Squishling::Image`s](images.md) and `Squishling::Document`s (PDFs) sent with the conversation's first message (`[]` when none were) |
| `system_prompt`, `output_schema` | the purpose (with `append_to_purpose` sections) and the strict schema |
| `model`, `provider`, `adapter`, `params`, `cache` | the step it went to (`adapter` is its name from `config.adapters`, `nil` for the default; `cache` is `false` when [prompt caching](configuration.md#prompt-caching) was off for it, and `{ scope: :system }` by default) |
| `role`, `sample`, `attempt`, `attempts` | `nil`/`:sample`/`:judge`, `"a"`, and where it is in the escalation |
| `conversation` | the chat it belongs to |
| `errors` | the validation messages a retry or escalation carried back to the model |
| `forwarded_rejected` | the rejected output forwarded to the next step (`nil` with `forward_rejected: false`) |
| `candidates` | for a judge, the two samples |
| `messages`, `reply`, `failed?` | the conversation as sent, and the `Adapter::Response` (or error) that came back |

`fake.conversations` groups the requests by chat: a retry on the same step shares one, and an escalation to a new
step starts a new one. `fake.requests_for(sample: "a")` (or `apprentice: true`), `fake.models`, and `fake.arguments` are
shortcuts.

## Asserting the LLM was not called

```ruby
assert_no_llm_call { RegexInferrer.call(sample_turns: easy_turns) }   # then: refute result.squished?
assert_llm_calls fake, 2
```

`assert_no_llm_call` fails even if the code under test rescued the error that stopped the call.

**A safety net for the whole suite.** In a suite-wide `before` hook, `forbid_provider_calls!` makes any request that
reaches the provider raise `ProviderCallError` naming the squished method (`"RegexInferrer#call reached the provider…"`),
so a missing script fails at the call, not far from it. Installing a fake replaces it.

## Checking what a hardened path reads

Ruby you wrote for the common inputs can agree with the LLM on every recorded call and still skip a line it has never
seen. An `InvoiceParser` that picks out the `Total:` line answers an invoice with a rebate under it, and the rebate is
lost: no error, so the LLM is never asked. `assert_no_unread_text` looks for that without a model. It takes the calls you
recorded, adds a line or a sentence to one String input, one place at a time, and fails if the Ruby path still answers a
copy.

```ruby
calls = recorded_invoices.map { |document| { vendor: "acme", document: document } }

assert_no_unread_text InvoiceParser, calls, field: :document

report = Squishling::Testing.unread(InvoiceParser, calls, field: :document)   # the counts, without failing
report.served    # => 2316: copies the Ruby path still answered (report.examples has the first three)
report.refused   # => 884: copies that went to the LLM
report.raised    # => 0: copies that raised to the caller, without trying the LLM
```

Calls the Ruby path doesn't answer as recorded are left out, and `SetupError` is raised if that leaves none. Pass
`lines:` and `sentences:` to add your own text, `method:` for a method other than `call`, and `receiver:` for a class
whose constructor takes arguments. Apprentice mode and experiments are off while it runs. Passing is a floor, not a
proof: it says the path answers none of these few added texts, not that it notices every change. Where a path skips
text on purpose (a footer, a greeting), match that text exactly, so that anything else still goes to the LLM.

## Stubbing a squished class for its callers

Callers of a squished class shouldn't run Squishling at all. These make `Klass.call` return a real, schema-validated
typed result, or raise the real error class, without `allow(...).to receive`:

```ruby
stub_squishling_result(PatternGenerator, regex: "x")                          # squished? is true
stub_squishling_result(PatternGenerator, { regex: "x" }, squished: false)     # as the Ruby path would return it
stub_squishling_result(PatternGenerator, regex: "x") { ... }                  # for the block only
stub_squishling_result(IsUrgent, false)                                       # a boolean or nullable schema: any one value

stub_squishling_error(PatternGenerator, :invalid_output, errors: ["bad"], raw: "{}", attempts: 2, models: %w[a b])
stub_squishling_error(PatternGenerator, :llm_error)           # also :rate_limit (retry_after:), :configuration, :disagreement (candidates:, verdict:, reason:)
```

Attributes that don't satisfy the method's `output_schema` raise `Squishling::Testing::SetupError` when you stub, so a
stand-in can't drift from the real result type. Pass `method: :triage` for another squished method. The stubs are
removed after each test. A stub applies to that class only, not to its subclasses, which keep their own behavior. The
hook that makes a stub possible stays on the class for the life of the process, even after `Testing.reset!` has
removed the stub (it is inert, but keeps the class alive), so stub the classes of your suite, not one per test.

## Running parts of a method without a model

```ruby
squishling_validate(Klass, { "regex" => "[bad(" }, text: "x")   # => ["regex is not a valid Ruby regex"]
squishling_fallback_for(Klass, Squishling::LLMError.new("x"), text: "x")   # the typed fallback result
squishling_preview(Klass, text: "x")
# => { system_prompt:, user_message:, images:, documents:, output_schema:, step: }   # for snapshot tests; makes no request
```

Arguments are keywords, or `args: [...]` for positional ones; `receiver:` supplies an instance for a class whose
constructor takes arguments; `method:` names a squished method other than `call`. (A squished method with a parameter
called `args`, `receiver`, or `method` can't be given it as a keyword here.) `squishling_preview` doesn't advance model rotation.

## Replies derived from the schema

```ruby
valid_reply_for(Triager)                                  # => { "priority" => "example", "team" => "example" }
valid_reply_for(Triager, team: "billing")                 # overrides
invalid_reply_for(Triager, violating: :score)             # out of its range, enum, or type
invalid_reply_for(Triager, violating: :score, how: :missing)   # :enum, :range, :type, :null, :missing
```

Both accept a squished class, a `Squishling::Schema`, or a schema Hash, and are checked against the schema before they
are returned, so a test that doesn't care about the content stays valid when the schema changes. A schema it can't
satisfy on its own (a `pattern`, an unsatisfiable conditional) raises `SetupError` and asks for overrides.

## `squawk` and outer-loop agents

```ruby
capture = with_squawk(capture_squawk) { Klass.call(text: "x") }
capture.calls.map { |call| call.metadata[:attempt] }    # output:, error:, and metadata: of every attempt
```

`with_squawk` swaps `config.squawk` for the block and puts the previous hook back, so an app-wide hook that enqueues
a job isn't run in tests. A `squawk:` set on a class or method still takes precedence over the configured one.

The capture also records the [report of a stopped call](failures.md#a-call-that-is-stopped) (`metadata[:stopped]` is
`:budget` or `:disagreement`). `stub_error` replaces the method without running Squishling, so it reports nothing.

An outer-loop agent you configured *before* `fake_squishling` keeps working while the fake is installed (it is chained behind
the fake's own). Configure it first: one assigned afterwards replaces the fake's, and then sample and judge scripts
can't tell which request is which. If that agent defines [`report`](outer-loop-agents.md#reports-and-output-report), it is
sent the scripted replies as output like any reports (`with_squawk` doesn't stop it); the fake's agent passes `report`
on only when yours defines one.

## Apprentice mode

An [apprentice's](apprentice.md) shadow run makes real requests, so once a class declares `apprentice_mode:`, its
tests meet a forbidden or unscripted request on every call the Ruby path answers. There are three helpers for this.

**Turn shadow runs off** for the tests that only check the Ruby result. `disable_apprentice!` sets
`config.apprentice_enabled = false` until `reset!`, so call it in a suite-wide `before`/`setup`.
`without_apprentice { ... }` does the same for one block.

```ruby
RSpec.configure { |config| config.before { disable_apprentice! } }
```

**Script the shadow run separately.** `script.apprentice` answers the shadow run's escalation attempts, ahead of any
`step` rule, so one test can give the LLM-routed calls one reply and the shadow run another. It takes the same
`model`, `provider:`, `adapter:`, and `attempt:` as `step`, and leaves a shadow run's samples and judge to `sample` and
`judge`. Without it, `step` answers shadow requests like any other.

**Record the reports.** `with_apprentice { ... }` turns apprentice mode on for the block (even after
`disable_apprentice!`) and returns a capture of every shadow run's report. The report hook the class declares still
runs; the capture is told after it. On `:thread` (or any runner with `drain(timeout:)`), it waits up to 5 seconds for
the runs still pending before it returns, and raises `SetupError` if some still are. A custom runner without `drain`
isn't waited on, so its late reports are missed: keep tests on the default `:inline` runner.

```ruby
llm = fake_squishling do |script|
  script.step.reply(priority: "medium", team: "api")        # calls squish_when sends to the LLM
  script.apprentice.reply(priority: "low", team: "api")     # the shadow run
end

capture = with_apprentice { TicketTriage.call(ticket_text: "Checkout is down") }
report = capture.reports.first
report.match           # => false
report.ruby.priority   # => "high" (what the caller got)
report.llm.priority    # => "low"
report.outcome         # => nil, or with apprentice_mode key: an outcome such as :different
report.error           # => nil, or what ended the shadow run
llm.requests_for(apprentice: true).size # => 1 (each Testing::Request also has apprentice?)
```

**Test what you report.** `Squishling.record_outcome` is told to the outer-loop agent you configure, so a test can give it a
recording one (with an `outcome` method) and check what the person's choice was reported against. Take the request id from
the capture's report, as your report hook does, and a retry that makes the accepted request `.2` is covered by scripting the
shadow run's first reply to fail:

```ruby
agent = Class.new do
  attr_reader :outcomes
  def initialize = @outcomes = []
  def around(_call) = yield
  def outcome(outcome) = @outcomes << outcome
end.new
Squishling.configure { |config| config.outer_loop_agent = agent }

fake_squishling { |script| script.apprentice.reply({ priority: 1 }, { priority: "low", team: "api" }) } # attempt 1 is off schema
report = with_apprentice { TicketTriage.call(ticket_text: "Checkout is down") }.reports.first

Squishling.record_outcome(request_id: report.metadata[:request_id], chosen: report.ruby, apprentice: report.llm)
agent.outcomes.first.request_id # => ends with ".2"
```

## Experiments

An [experiment](experiments.md) sends real calls to two arms. Under `Squishling::Testing` that would make a test's
result depend on a hash, so experiments are off once you install the fake adapter (`fake_squishling`) or forbid
provider calls: every call gets the champion, and `Testing.reset!` puts `config.experiments_enabled` back.

**Run one arm** with `with_challenger(klass, :name) { ... }` or `with_champion(klass, :name) { ... }`. They put every
call of the class's experiment in the block on that arm, whatever its window or `traffic_percent:` says, and raise
`SetupError` for an experiment the class doesn't declare.

**Script one arm** with `script.step(arm: :challenger)` (or `:champion`), which answers only that arm's requests and
takes the same other options as `step`. Each `Testing::Request` has `arm` (`:apprentice` for an
[apprentice's](apprentice.md#tags) shadow run, `nil` outside an experiment), and `requests_for(arm:)` selects by it.
`step(arm:)` takes only the experiment's arms: script a shadow run with `script.apprentice`.

```ruby
llm = fake_squishling do |script|
  script.step(arm: :challenger).reply(priority: "low", team: "api")
  script.step.reply(priority: "high", team: "api")
end

result = with_challenger(TicketTriage, :haiku_is_enough) { TicketTriage.call(ticket_text: "...", account_id: 1) }
result.priority                                # => "low"
llm.requests_for(arm: :challenger).first.model # => "claude-haiku-4-5"
```

The app's outer-loop agent still gets each exposure (`experiment(exposure)`), so a test can check what it records.

## How it works

`fake_squishling` assigns a `Squishling::Testing::Adapter` (a `Squishling::Adapter::Base`) as `config.adapter`
(routing every name in `config.adapters` to it too), and an outer-loop agent that tells it which role, sample, and attempt
each request is. Because it sits behind the same interface as the real adapters, it needs no knowledge of RubyLLM or
any provider, and it is covered by Squishling's own specs.
Call `Squishling::Testing.install` and `.reset!` yourself if you use a test framework other than the two above.
