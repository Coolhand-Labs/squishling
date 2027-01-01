# Development Guidelines

Rules for any agent (or human) working in this repo. `CLAUDE.md` imports this file.

## What this gem is

Squishling makes Ruby classes *elastic*: a squished method takes its hardened path (your code, no model call) or sends
its inputs through an LLM (through an adapter: [RubyLLM](https://rubyllm.com), any OpenAI-compatible endpoint, or your
own), returning a strict-schema-validated,
typed result. Both paths must return the same type — that contract is the whole point of the gem.

## DSL principles

The DSL is the product. A squishling class should read like natural Ruby in any host class, and the defaults
should already do the useful, safe thing. Judge every new option or macro by how the class that uses it reads, before
how it is implemented.

- **Show the class.** A proposal or PR for a new option or macro includes a real class using it (not just a
  signature), and it has to read aloud as a sentence. If it needs a paragraph to explain, rename it or fold it into a
  word the gem already has.
- **Opinionated defaults.** Zero config does the useful thing, and opting out is one word.
- **One concept per macro, named `squish_*`** (`squish_when`, `squish_validate`, `squish_rescue`, `squish_fallback`,
  `squish_context`). Where a macro has a per-method form, its keyword is the macro name without the prefix (`when:`,
  `validate:`, `fallback:`), and `squish!` is the imperative form. (`squish_failure_context` is class-level too.) `both_paths:` and `squish_rescue` are class-level
  by design.
- **`false` means off, and silences what is inherited** (`squawk: false`, `append_to_purpose false`,
  `squish_validate both_paths: false`). Overrides use the keywords `squish!` already takes.
- **Layering is always method over class over config**, and subclasses inherit. A setting that makes sense
  globally gets a `Squishling.configure` option with the same default as the DSL, and an example in `examples/`
  that sets it with a comment saying what it means. Settings that name code (`squish_rescue`'s errors) stay in the
  class.
- **Names say what happens.** `both_paths` over `ruby`, a macro that mirrors a Ruby idiom (`squish_rescue` is
  `rescue_from`) over a new verb.
- **Extend a word before adding one**, and avoid flag soup: a second boolean needs a reason.

## Verify before you push

```bash
bundle exec rake    # RSpec (offline, adapters faked or stubbed) + RuboCop — both must pass
```

CI also runs [exhale](https://github.com/tools4imps/exhale-ruby) (duplication and complexity gate, whole-codebase
sweep). Run it locally with `bin/exhale dry --include-tests` and `bin/exhale complexity`; don't
introduce new duplicate code or methods over the complexity floor.

After the feature or fix is built and `rake` is green, run `/loop-review` until it comes back clean (see
[Review and release skills](#review-and-release-skills)).

Live provider tests are in `examples/` (`bin/live-examples` runs them all, loading keys from `~/.zshrc`; or
`bundle exec ruby examples/<provider>_example.rb`). They need real
API keys and cost money, so they run during `/prep-release`, not in CI. Never delete an assertion, mark a
spec pending, or rescue-and-swallow to get green.

## Runtime dependencies

The gem's runtime dependencies are `schematist` (the schema DSL RubyLLM 2.0 uses) and `json_schemer`. Keep it that
way:

- **Never add a provider SDK** (`openai`, `anthropic`, `google-generativeai`, …) or an HTTP client gem. Providers are
  reached through an adapter: RubyLLM's (`ruby_llm` is an optional gem, loaded only when its adapter is built, and a
  development dependency here) or the OpenAI-compatible one (stdlib `Net::HTTP`). No code outside
  `lib/squishling/adapters/` may call `RubyLLM` or an HTTP client.
- Development-only gems go in the `Gemfile`'s `:development, :test` group, never the gemspec.
- No Ruby-version-conditional gems in the `Gemfile`: the committed `Gemfile.lock` is installed in frozen
  mode on every Ruby in the CI matrix (3.3–4.0), so it must resolve identically everywhere.
- `examples/`, `spec/`, `bin/`, and agent files are excluded from the packaged gem (see the gemspec).

## Design invariants

Flag any change that breaks one of these; they are behavior contracts, not style:

- **Strict schemas only.** Squishling always requests strict structured output and rejects `strict: false`
  (the OpenAI-compatible adapter's explicit `structured_output: :json_object`/`:none` modes, for servers without it,
  put the schema in the prompt instead; local validation is the guarantee either way).
  Every key is required; "not provided" is expressed as a nullable (`optional`) field. The DSL emits that; a raw Hash
  schema has to say it, and `Schema.new` refuses one that doesn't (`SchemaStrictness`, checked on the schema as sent to
  the provider, so not the local-only conditionals): every object with `properties` lists all of them in `required` and
  sets `additionalProperties: false`, at the root, in nested properties, `items`, `$defs`/`definitions`, union branches,
  and every `$ref` target, as a `ConfigurationError` naming JSON paths, never values (`Squishling.verify` reports it too).
  An object with no `properties` (a free-form map) isn't covered.
  Before any of that, `Schema::Structure` refuses a keyword that holds the wrong kind of value (`properties: "x"`,
  `items: 5`, `anyOf` that isn't a list) as a `ConfigurationError` naming the JSON path, never the value, so a raw
  schema doesn't reach json_schemer's own `NoMethodError`; a `$ref` target is checked the same way as it is resolved,
  and a parse error json_schemer still raises for a keyword nothing walks to (`Structure.guarding`, around the build
  and ref resolution only) becomes a `ConfigurationError` naming the error's class, never its message.
- **Adapters are the only code that talks to a provider.** An adapter (`Adapter::Base`, `#complete(request)`) is
  stateless: Squishling owns the conversation, validation, retries, and escalation. It raises `ConfigurationError`
  (never retried) or `LLMError`; any other exception propagates unwrapped. A provider's own message, response body,
  and API key never go into an error or log. An adapter keeps its credentials (an API key, headers that may carry
  one) in a `Secret`, not in plain instance variables, so no serializer can write them out. The OpenAI-compatible
  adapter refuses to send a credential over plain `http` to a non-loopback host (unless `allow_insecure_http:`),
  caps a response's size (`max_response_bytes`) and time (`total_timeout`), and refuses a compressed one; those
  limits are non-retried `LLMError`s that name the limit, never the URL or the response. A failure status is still
  classified by its status when its body is compressed or over the cap (the body is dropped unread), so a limit never
  turns a credentials or endpoint mistake into an `LLMError`. Adapters run on worker
  threads for samples, so they hold no unsynchronized state. Built-in and custom adapters share one `Adapter::Registry`; there is no private path for the
  built-ins. `config.adapter` is the process-wide default; unset, it auto-detects `ruby_llm`. It may also be a list of
  candidates (`Adapter::Candidates`: the first entry that is registered, has its gem (`Adapter::MissingGemError`), and
  is `available?` is used; an entry not yet registered is built when it is, its kept options in a `Secret`; when none is
  usable, a `ConfigurationError` at resolution naming the skipped ones, never their options, and never a fall back to
  auto-detection; asked each time, never cached; the `config.adapter` reader returns the `Candidates` for a list).
  `SQUISHLING_ADAPTER=<name>` (`Adapter::Override`, read at resolution, never at load) replaces the default adapter
  ahead of `config.adapter`: it names a `config.adapters` entry, else a candidate, else the one adapter already
  configured (in `config.adapters`, the candidates, or `config.adapter`) of that registered class (a single
  `config.adapter` of exactly that class, else exactly that class, else a subclass instance; more than one is a
  `ConfigurationError` naming where they are configured, never options),
  else a registered adapter built bare; an unknown name is a `ConfigurationError` that never repeats the value; a
  step's `adapter:` still wins for that step, and `Testing`'s `adapter_override` (`Configuration#adapter_for`, nil name
  included) wins over everything. `config.adapters` names
  more (built when assigned), and an escalation step picks one with `adapter:` (nil is the default), so one escalation
  can mix adapters: `LLMClient` resolves each step's adapter once per call (`Configuration#adapter_for`), and an
  unknown name is a `ConfigurationError` when a call starts, before its first request. Every adapter keeps this
  contract on its own; a `ConfigurationError` from any of them still ends the call.
- **Classifying a provider failure is the adapter's job; what happens next is Squishling's.** The line is fixed:
  - *The adapter defines* which error a provider failure is: `LLMError` (worth another attempt: 5xx, timeout,
    connection, a prompt too long for the model; its `RateLimitError` subclass for a rate limit), `ConfigurationError`
    (credentials, billing, model or endpoint), or `RequestRejectedError` (the provider refused the request). Only it
    knows its provider's status codes, error bodies, and wording for an overlong prompt. `Adapter::Base#http_failure`
    is the shared status mapping (429 → `RateLimitError`, an `LLMError` carrying `retry_after` from the `Retry-After`
    header the adapter passes in as `retry_after:`, parsed to seconds and capped by the internal `Adapter::RetryAfter`;
    408/413/5xx, no status, or a success status → `LLMError`; 401/402/403/404/3xx → `ConfigurationError`; every other
    4xx → `RequestRejectedError`), and `Adapter::Base#context_length?` is the hook where an adapter decides a rejection
    is an overlong prompt (the default reads only the structured `context_length_exceeded` code or type).
    An adapter may match a provider's documented wording for an overflow (the OpenAI-compatible one does, narrowly; a
    match is never repeated), but
    where it can't tell it raises the general error, which errs toward `RequestRejectedError`: that is never
    absorbed by a fallback, so a misjudged setup mistake can't be hidden.
  - *Squishling manages* what follows from the class it is given: retry and escalation (`LLMError` and invalid
    output move on, except that a `RateLimitError` skips the rest of its step's attempts; `ConfigurationError` never
    does), `squish_fallback` (absorbs `LLMError`, a `RateLimitError` included, never a
    `ConfigurationError`), the token budget, and `squawk`. Squishling core never inspects a provider's status,
    code, or message; it sees only the adapter's error classes.
- **Guards route before the hardened path, and say which one fired.** `squish_when` takes a block, callables, or both
  (`squish_when false` clears), and a method's `when:` takes one, an Array, or `false`: a guard gets the method's
  inputs as keywords (`Guards.fires?`: a Proc runs on the instance, any other callable is `call`ed) and a truthy one
  sends the call to the LLM. Declarations in one class stack in order, the first truthy one routes
  (`Definition#firing_guard`), the nearest class that declares any replaces its parent's whole set
  (`squishling_guards`), a method's `when:` replaces the class's (`false` is `[]`), and a bare `squish_when` is a
  `ConfigurationError`. Squishling never wraps a guard's exceptions. The debug log names the guard that fired
  (`Guards.reason`: a built-in's label, a block's source location), never the input's value. The built-ins
  (`Squishling::Guards.unrecognized_lines`, `.unknown_keys`, `.violates`, `.unexpected_type`) check their arguments
  when declared, with errors that name the position, never a value, and fail closed on a missing or unreadable
  input, or a `known:` pattern that runs out of time (`Guards::MATCH_TIMEOUT`, per pattern and line, on a copy of the
  Regexp unless it has a timeout of its own; the warning names the guard, never the line);
  `Squishling.verify` checks each guard's
  keywords or input name without running it. Apprentice mode treats a guarded call like any routed call: no shadow run.
- **Same type from both paths.** Hardened returns (and fallback returns) are validated against the
  schema and typed exactly like LLM results. With `validate_both_paths` (or `squish_validate both_paths: true`) the
  hardened path's return also goes through the field rules and `squish_validate`, and a rejected one is handed to the
  LLM; a fallback return never is.
- **Validate everything that comes back.** Adapters do not validate structured output and some providers
  don't enforce strict mode; Squishling's own `json_schemer` validation is the guarantee. Conditional keywords
  (`if`/`then`/`else`, `dependentRequired`, `dependentSchemas`) are enforced locally and never sent to the
  provider (`Schema::LOCAL_ONLY_KEYWORDS`). `pattern` is ECMA-262, as JSON Schema says (`Schema::REGEXP_RESOLVER`,
  json_schemer's `regexp_resolver: "ecma"`), so `^`/`$` anchor the whole string, never a line; json_schemer's
  default is Ruby's regexp, where they'd let a reply carry text after a newline. Every schema is built with it,
  `Squishling.verify`'s check included, and `Schema::Patterns` checks every `pattern` and `patternProperties` key of
  every schema in the tree (not data under an extension keyword, `$comment`, or `default`) when the schema is built,
  so Ruby-only syntax is a `ConfigurationError` naming the schema path, never a first-response surprise. A pattern
  only a `$ref` into such data reaches is caught in `validator_for` instead, naming the pattern but not its path.
- **The escalation decides attempts.** A level declares either `model:` (one attempt) or `escalation:` (ordered
  steps with `attempts:`, optionally explicit `priority:`, whose old name `order:` is deprecated); there is no
  separate retry count, and levels are never merged. Steps tied on priority are one tier that rotates per call
  (`Rotation`, counted per class and method): the first model alternates, and the tier's other models are tried before
  the next priority. `rotate: false` pins a tier. A step's `include_when:` Proc (inputs as keywords, on the instance)
  drops it from a call before rotation; a call left with no steps raises `ConfigurationError`.
  Invalid output and `LLMError` move on to the next attempt (a same-chat retry that returns the reply it was just
  rejected for skips the rest of its step's attempts, reported as `repeated:` in `squawk` metadata);
  `ConfigurationError` never does. A `RateLimitError` (an `LLMError`) is no use retrying on the same model, so it skips
  the rest of its step's attempts and moves to the next step (`Rejections#next_attempt`; a sample, which is one model,
  raises it at once, and a judge skips the same way); with no next step it is raised (or goes to `squish_fallback`),
  and `squawk` reports it `final: true`. Squishling never sleeps on it: `retry_after` is the caller's to use.
- **A budget stops a call, never a request.** `max_total_output_tokens`/`max_total_input_tokens` (config, class,
  method, `squish!`; layered limit by limit, `false` lifts one) are checked before each request the call's `Run` makes
  (escalation attempts, sample rounds, judge attempts), against the tokens its `LLMClient` has tallied from the
  responses so far (mutex-guarded: samples add from worker threads). A request in flight is never cut short, so a call
  can end above the limit by one request; a response without token counts adds nothing. The input total counts cache
  writes but, unless `budget_counts_cache_reads` is set, not cache reads. It raises
  `BudgetExhaustedError`, an `InvalidOutputError`, so `squish_fallback` and the "no second rescue path" rule hold.
- **Error taxonomy.** Everything Squishling raises inherits `Squishling::Error`: `ConfigurationError`
  (setup mistakes; never retried, escalated, or passed to fallbacks; a provider 400 or other rejected 4xx is its
  `RequestRejectedError` subclass), `InvalidOutputError` (bad output after every attempt in the escalation;
  `BudgetExhaustedError` is its subclass for a spent token budget), `LLMError` (provider/transport failure after the
  adapter's HTTP retries, `cause` per the adapter, see the invariant on provider text below; `RateLimitError` is its
  subclass for an HTTP 429, with `retry_after`, the provider's `Retry-After` in seconds or nil), `InputRejectedError`
  (an input refused before any request; see the pipeline invariant below). Never wrap or swallow
  exceptions raised by the user's own Ruby code. Two deliberate hand-offs to the LLM exist: an error the class names
  with `squish_rescue`, and a hardened return rejected under `both_paths` (`HardenedPath`). Neither takes a
  `ConfigurationError` or an exception from the user's own `squish_validate` or field `validate:` rule, and the
  rejection stays on as the `cause` if the LLM fails too. Nothing is rescued unless the developer names it.
- **Model output leaves the process only through `InvalidOutputError#raw`, the opt-in `squawk` hook, an
  outer-loop agent's own `report` method, and an apprentice's opt-in `report:` hook** (its `llm:` result;
  `config.apprentice_listener`, set only by `Testing.with_apprentice`, gets the same report), plus the failure messages an
  outer-loop agent's `invalid_output(rejection)` is given (see the outer-loop agents bullet: they can quote a model-chosen
  key name, and the Coolhand outer-loop agent sends them to Coolhand by default), and the same kind of message as an
  experiment exposure's `error_message`, set only when a challenger reverted (a Squishling error's message;
  for an error of the developer's own that `revert_on:` names, only its class name, never its message). An outer-loop agent's
  `report(output:, metadata:, error:)` is sent squawk's reports, so an agent receives output only by defining
  that method on purpose (see the outer-loop agent bullet). `Squishling.record_outcome` is the one other way: the
  app hands it the answer a person chose and, if it likes, the apprentice's result it kept from a report, so Squishling
  reads no output for it (see the outer-loop agent bullet). That is the app's own disclosure and is never gated by
  `report_baseline_output:`/`config.apprentice_report_baseline_output` (the call names no definition, and where the
  person kept the hardened answer `chosen` is that answer), so an app that opted a method out passes `record_outcome` only
  what it means to share. Error
  messages and `config.logger` lines carry parse positions and schema paths, never the response itself (the
  documented exceptions are model-chosen extra key names, which `InvalidOutputError#error_details` tags
  `model_derived?` (`Schema#validate` keeps the pointer it quotes to one line and 100 characters), and
  the developer's own `squish_validate` and field `validate:` messages).
  A provider's or transport's own message is the same: ours carry the error class and HTTP status (a 400's
  `RequestRejectedError` adds the body's status and code when they are plain tokens, as `provider_status` and
  `provider_code`). The cause chain is covered too, since error trackers walk it: only adapters set `cause`, and an
  adapter puts a provider exception that carries a response body there only as `sanitized_cause` (`Adapter::Base`; an
  `Adapter::ProviderFailure` with the class, HTTP status, and backtrace, built fresh, never a copy of the original).
  The RubyLLM adapter's `keep_cause: true` is the developer's opt-in to the original; core never touches `cause`.
  Transport errors that carry no body may stay as the cause.
- **Apprentice mode never changes what the caller gets.** With `apprentice_mode:` (class, method; `config.apprentice_report`
  and `config.apprentice_runner`), a call that the implementation answered returns that result, and `Apprentice.shadow`
  also runs the LLM path (`Invoker` directly, never `invoke_llm`, so `squish_fallback` is not used). It doesn't run after
  `squish_when` routed the call, after `squish!`, when the hardened path raised, or on an inner call (`super`, or recursion: `Router.nested?`). Every failure of the
  shadow run, the developer's own `when:`/`compare:`/`key:`/`squish_validate`/`call_id:` exceptions included, goes to the report hook's
  `error:` and a log warning, never to the caller. This is a deliberate exception to "never swallow the user's
  exceptions". Only the report hook's (and an outer-loop agent's `apprentice`) own exceptions propagate (inline runner; a
  background runner logs them), and so do `Squishling::Testing`'s errors (a background run holds them for the next
  `Apprentice.drain`, which `Testing.reset!` calls). The request is built (`Invoker#prepare`: purpose procs, payload) and
  a declared `call_id:` resolved on the caller's thread before the job is handed to the runner. On a non-inline runner
  the hardened result and the inputs are copied there too (the inputs' Hashes, Arrays, Sets, and Strings; other objects and
  the receiver are shared live), so the job's `compare:`/`key:`/`squish_validate`/`include_when:`/report never see what the
  caller changes after returning. The job pushes its own `:llm` Router frame (`Router.within`) on whatever thread runs
  it. Unlike sample workers, `Apprentice::ThreadRunner` threads enter the Rails executor, since the caller isn't
  waiting on them and holds no share for them. Its requests are tagged like an experiment arm's (`Definition#apprentice_tags`,
  through `experiment_tags`): `"Class#method:apprentice"`, `:apprentice`, and a fingerprint of what it sends and how its output
  is checked (`Definition#apprentice_fingerprint`, digested by `Experiment.fingerprint` as a challenger's is; built inside
  the shadow run, so a skipped call never pays for it), in `squawk` metadata and an outer-loop agent's `Call`; a
  served call of the method has none. An outer-loop agent that
  responds to `apprentice(review)` gets an `Apprentice::Review`: the hardened result as JSON data (nil under `report_baseline_output: false`, method over class over `config.apprentice_report_baseline_output`, which keeps the hardened result from every agent), the
  verdict, the `key:` outcome, the run's tags, settings summary, request ids, both latencies, tokens, and the declared
  `goal:` (never part of the fingerprint), and only the
  class of any error (an `InvalidOutputError` carries the output), never the model's output. The Coolhand outer-loop agent sends it as feedback by `client_unique_id` when the gem supports one,
  and, with `experiment_service`, as a shadow test (`CoolhandExperiments#shadow_exposure`): a `traffic_mode: "shadow"`
  registration once per process and fingerprint (with the `goal` at its top level, as an experiment's registration has
  its `goal:`; the key is left out when none is declared), then one exposure per shadow run, a failed one included, with the
  hardened result as a top-level `baseline_output` capped at `ExperimentPayloads::MAX_BASELINE_OUTPUT_BYTES` (dropped, and
  flagged `baseline_output_truncated`, above it).
- **An experiment never changes the contract, and never fails a call.** `squish_experiment` (`Experiment`, declared
  once per method, frozen) tests one challenger against the method as declared (the champion). The challenger is a
  `squish!` declared in advance (`Definition#for_challenger`, layered by the same `Layering#overlay` as `for_call`),
  plus `squish:`, `implementation:`, `revert_on:`, `arguments:` (a Hash of argument name to a Proc that replaces that
  one argument's value, instance_exec'd like a field's `validate:` rule, applied only to a call assigned to the
  challenger's share and only when the caller actually passed that argument, via `Experiment::Arms#resolved_inputs`
  just before the request is built, on its own `PlainCopy` of the inputs (Hashes, Arrays, Sets, and Strings copied
  all the way down, as an apprentice's snapshot is; other objects stay shared), so a transform changing its value in
  place can't change the caller's argument or the reverted challenger's champion retry; when the input pipeline
  refuses the transformed inputs but accepts the champion's own, `Invoker#blame_transform` tells the trial
  (`Trial#input_refused!`, which costs one more sanitizer pass over the champion's inputs) so it reverts like an
  `LLMError`, while a refusal the champion's inputs get too, or any other `ConfigurationError`, still propagates), and
  an `output_schema_override` that redeclares top-level fields
  with new rules (`Schema#with_overrides`: same names and types, checked with `Schema.shape` through references to
  shared definitions, and a definition it changes applies to those fields only, `Schema::Redeclaration`; the
  challenger's `Definition#call_schema` sends them and checks model output and its own `implementation:`'s result
  against them, sharing the champion's result class, while the method's own implementation on the challenger arm is
  held to the champion's schema, `Arms#result_schema`); it can't change a field's type,
  add or remove a field, or change `squish_validate`, `squish_fallback`, `squish_when`, `squawk`, `call_id:`, or the
  sanitizers, so both arms return the same type. The arm is chosen in `Router.dispatch` (`Experiment::Trial.start`) by hashing the
  experiment's key and the unit (`split_by`, else the call id) into 10,000 buckets (`Experiment::Assignment`): no
  randomness and no stored state, so every process agrees and a ramp only moves units onto the challenger (and the hash
  is unsalted, so a caller who controls the `split_by` input, or the call id when there is no `split_by`, picks its
  arm, and `unit_bucket` is a weak pseudonym, reversible for a small unit space: docs/experiments.md#trust); a nil unit,
  or one that can't be hashed the same way everywhere (anything but a String, Symbol, or Integer, or a String that isn't
  valid text; a String of another encoding is converted to UTF-8), gets the champion, unreported, with one warning per
  experiment and kind (nil, unusable) that names its class, never the value (the unit comes from the caller's input,
  so it never fails a call; an error a `split_by` Proc itself raises is the developer's own code and propagates).
  Outside the window, with `config.experiments_enabled` false, or under `Testing` (unless
  `with_challenger`/`with_champion` forces an arm), nothing is assigned or tagged. A failing challenger reverts
  to the champion only on `InvalidOutputError`/`LLMError`, an error its `revert_on:` names (a
  `StandardError`, never a `Squishling::Error`), or the one other `Squishling::Error` that can revert: the input
  pipeline's refusal of the challenger's own `arguments:`-transformed inputs, when the champion's own inputs pass the
  same pipeline (the refusal is an `InputRejectedError` or a pipeline `ConfigurationError`, never a setup mistake),
  after `squish_rescue` and before raising, and only when the arms answer
  the call differently (otherwise the call is served as usual, `squish_fallback` included); such a challenger never
  runs `squish_fallback`, and the champion starts over with its own budget, its requests continuing the call's
  numbering, and a recursive call after the revert on the champion too (the fact is `reverted`, apart from
  `fallback`, which means `squish_fallback` answered).
  This is not a second rescue path: `squish_fallback` stays the call's only fallback. Squishling judges nothing and
  counts nothing: it tags each request (`Call#experiment`/`arm`/`fingerprint`, squawk's `experiment:`/`arm:`/
  `fingerprint:`/`rescued:`) and tells an outer-loop agent that defines `experiment(exposure)` about every exposed
  call (one the arms would answer differently; a nested call is part of the outermost one), and one that defines
  `experiment_ended(ending)` once per process after the window (`Experiment::Notices`, which also sends the optional
  `squawk_on_end:` report; both run inline on the first call after the window closed, so an exception either one
  raises is logged by class, never raised, and the notice is not sent again: the notice never ends a call, even under
  the Coolhand agent's `raise_errors: true`). An agent's optional `experiment_running?(key, fingerprint)` can stop
  an experiment early: `Experiment#live?` asks `OuterLoopAgent.experiment_running?` on the call's thread, and only a
  `false` sends every call to the champion (untagged, unreported, logged once per revision); `true`, `nil`, or no hook leaves it running.
  The Coolhand agent answers from `experiment_status` without blocking a call (`Coolhand::ExperimentStatus`: the last
  answer per key, refreshed every 30 seconds on a background worker; no answer means running, so an experiment
  Coolhand hasn't registered yet still starts). An `Exposure` carries metadata and facts, never inputs, output, or a unit's value (only its
  bucket); its `error_message` is set only when the challenger reverted: a Squishling error's message under the
  rejection-feedback rules, and for an error of the developer's own (`revert_on:`) just its class, never its message.
  A method uses an experiment or apprentice mode, never both (`Verifier::ExperimentCheck`).
- **Every request has an id.** `Run` gives each call a `call_id` (UUID) and `LLMClient` each request
  `"<call_id>.<n>"` (`OuterLoopAgent::Call#call_id`/`request_id`, mutex-counted since samples run concurrently). `Run#origin`
  maps a produced result to the request that answered it, so a later report (an apprentice's) can name it. The id is
  Squishling's UUID unless the caller supplied one with `Squishling.with_call_id` (`CallId`: fiber-local, validated up front,
  claimed once by the first squished call started in the block, so request ids stay unique within it; across blocks
  that is the caller's job; the block is yielded a `CallId::Handle` with `call_id` and `accepted_request_id`, the request
  whose output the claiming call accepted, since numbering is by start order and that isn't always `.1`), or a method's `call_id:` declaration (an input's name, or a Proc given the inputs; it
  applies to every call, a `with_call_id` id wins for the call it names, `Squishling.verify` checks it, and a repeated
  declared id is logged once per method, never naming the id); it goes to outer-loop agents, `squawk` and reports, never the
  provider.
- **A stopped call is reported to `squawk` once.** A `BudgetExhaustedError` or `DisagreementError` ends a call with no
  attempt of its own to report, so `Invoker` sends one final report for it (`stopped:`, `final: true`, no output), for
  built-in and custom harnesses alike, before `squish_fallback` runs. Each error is reported once, even when it passes
  through an outer squished call.
- **Every input passes through one pipeline: normalize, sanitize, serialize.** `Payload.build` (in `Invoker#prepare`,
  on the caller's thread, an apprentice's included) first normalizes the call's `{ arguments:, context: }`: files are
  recognized by duck typing (`Attachment`: an ActiveStorage blob/attachment, an upload, an IO, a `Pathname`, an
  image-extension `URI`, a binary `String` with a known file signature, never a text `String`) and read as an `Image`, a
  `Document` (a PDF, or a type waiting to be converted), or text. Then each sanitizer (`squish_sanitize`,
  `squish ... sanitize:`, `config.sanitizer`) runs a full pass in order config, class chain, method, offered every node
  as `value:`/`path:`/`reject:`; its return value always replaces the node, none can be switched off, and `squish!` can't
  bypass them. Then serialize: files become `{attached_image: N}` / `{attached_document: N}` placeholders (numbered per
  kind, deduped by content), and a file no adapter sends, or over `max_files`/`max_file_bytes`/`max_total_file_bytes` (the bytes of all the call's files together), is refused. Every
  refusal is one `InputRejectedError` listing each problem by path (only an identifier-shaped Symbol Hash
  key, a name the developer chose, is quoted; every String key is masked as `[key]`, and sanitizers are never offered
  keys: keys are schema, not data). It is not a `ConfigurationError`, so it is never retried, escalated, or absorbed
  by `squish_fallback`, and it never carries values, bytes, file names, or URLs
  (a sanitizer's own `reject.call` text is the developer's). A sanitizer's exceptions propagate, so nothing is sent.
  The hardened path, `squish_when`, and `squish_fallback` get the input as passed; the squawk `input`, judges, escalation, and
  `Testing.preview` are built from the sanitized payload. Sizes are checked before a file is read where they are known,
  and `max_files` and `max_total_file_bytes` as files are found, so an oversized or numerous input is refused without
  reading all of it (the file or collection that crosses a limit is read, at most one byte past the limit for a
  stream). Which media types an adapter
  takes (per step and model) is `Adapter::Base#media_types`; the client refuses the rest before any request.
- **File bytes leave only to the provider.** A `Squishling::Image` or `Document` argument goes to the provider (and a
  chat judge's) as a content part, with a placeholder in the JSON input; `inspect`/`to_s`/`as_json`/`to_json`/YAML
  describe it without its bytes or an image URL's query (Marshal refuses; see `Concealed`), so logs, errors, `squawk`, and serializers never
  carry them. An adapter that doesn't declare `images?` is never sent content parts. Squishling never downloads an
  image's URL, and the RubyLLM adapter hands RubyLLM the URL's media type (`Image.from_url(url, media_type:)`, or its
  extension), so RubyLLM doesn't download one to find the type out: an image URL with no known type is a
  `ConfigurationError` there. The RubyLLM adapter also builds each chat with RubyLLM's `auto_upload_large_files` off, so
  a file never goes to a provider's Files API, only inline with the request.
- **Only named context leaves the process.** The LLM sees method arguments, `squish_context` values, a
  `squish!` call's `context:`, and source the developer explicitly passes to `append_to_purpose` — never
  instance variables wholesale. Exceptions in context are sent as class and message only. An object that isn't plain
  data (not a JSON primitive, `Time`/`Date`, container, `Struct`/`Data`/`OpenStruct`, `Image`, or exception) raises
  `ConfigurationError` unless it defines `to_squishling`, so `as_json`/`to_json` can't send a model's every attribute.
  `to_squishling` wins over everything else except a `String`, `Image`, or `Document` (it is checked first in
  `Payload::Normalizer#call`, so it also shapes a `Struct`, `Data`, exception, or container subclass); an object is read as a file only when nothing more explicit
  applies: an `OpenStruct`'s members come first, then the duck-typed file shapes (`Normalizer#other`). An input nested
  about 100 levels deep (JSON's own limit, which the call's own `arguments`/`context` wrapper counts toward) is an
  `InputRejectedError`, not a stack overflow.
  Model-generated output goes to a provider in two places. Escalating to a new step forwards the previous step's
  rejected output (capped at
  `Invoker::MAX_FORWARDED_CHARS`) to that step's provider (and adapter), which may differ; a step can opt out with
  `forward_rejected: false`. The LLM is also told why the hardened path failed it (`FailureContext`, on by default;
  `squish_failure_context false` or `config.failure_context = false` sends none, and the class's setting wins): a
  hardened return rejected under `both_paths` is sent with the hardened result (cut at `failure_context_max_result_chars`,
  and only when it is a Hash, an Array, or a result made of plain data all the way down) and its schema, field `validate:`
  and `squish_validate` messages (at most `failure_context_max_messages`), and a built-in guard that routed the call sends
  its own description (the input's name, never its value; no result, the hardened path never ran). These go as the
  top-level keys `hardened_failure_messages` and `hardened_failure_result` of the first user message's JSON body, under a
  short note, never in the system prompt (so prompt caching holds), and through the sanitizers like any input. The
  note says the class's source is in the system prompt only if the developer appended it. A judged harness sends the
  judge's provider the purpose, the call's full input, and both candidate outputs, uncapped and with no opt-out, so a
  judge on another provider sees the input too (see
  `docs/harnesses.md`, "The judge").
- **Prompt caching stops at the system prompt by default.** `config.default_cache` is `:system` (`{ scope: :system }`):
  the cache point goes at the end of the system prompt (the stable purpose and input note), so a call's own data is
  never written to the cache; `true` (the request-wide point) is opt-in. `scope:` is Squishling's key and never reaches
  a provider (`Cache.provider_options`). Only the RubyLLM adapter acts on it (RubyLLM's `cache_until_here`, with no
  request-level `with_caching`); an adapter with no prompt caching of its own ignores `Request#cache`.
- **Params can't override what Squishling owns.** Provider-specific params are merged into the request alongside
  what the adapter builds (RubyLLM's `with_provider_options`; the OpenAI-compatible body, where Squishling's keys win), so `Params::RESERVED_KEYS` (model, messages, structured-output format, tools, streaming) stay rejected, and the RubyLLM adapter also
  refuses a `cache_control` param (`Cache.check_params!`: `cache:` owns where its cache point sits; the OpenAI-compatible
  adapter has no `cache:` and passes it on). A
  provider 400 is a `ConfigurationError`, never something a fallback absorbs.
- **No silent shadowing.** `include Squishling` raises `ConfigurationError` if the class inherits a method it would
  override (`Collisions`), and only adds the `result` alias when the class has no `result`. Classes' own methods win.
- **Verification makes no request and holds classes weakly.** Every class that does `include Squishling` (and each
  subclass) is recorded in `ClassRegistry`, a mutex-guarded `ObjectSpace::WeakMap`, so reloaded classes can be
  collected; a named class replaced by a reload is left out of `Squishling.squished_classes`. `Squishling.verify`
  builds schemas and checks resolved settings and callable keywords, collecting every problem; it never calls an
  adapter's `complete`/`judge` or runs the developer's own code, except that it resolves the default adapter (never
  through `Testing`'s override: `resolved_adapter`, not `adapter_for`), which builds adapters and asks their `available?`.
  Add new ahead-of-runtime checks to `Verifier`.
- **Thread/fiber safety.** Routing state is fiber-local; shared caches and `Rotation`'s call counts are mutex-guarded.
  Don't add unsynchronized class-level mutable state. `Run#samples` (every harness's samples, the squishsum ones
  included) sends the sample requests on worker threads (`LLMClient#concurrently`), and only the requests: parsing, validation,
  the harness's own code, and every Squishling callback (`squish_validate`, `compare:`, procs) run on the caller's
  thread, and a `Run`'s primitives raise `ConfigurationError` when called from any other. (The adapter carries its request
  context to the workers: `capture_context`/`with_context`. RubyLLM instrumentation subscribers fire on the worker
  threads.) Workers must not enter the Rails executor: the caller already holds it,
  and a second interlock share can deadlock against a pending code reload. The exception is an apprentice's shadow run
  on a background runner (`:thread` or a callable): its whole `Run` (`include_when:`, `squish_validate`, `compare:`, the
  report hook) runs on the runner's thread, as the owner of that `Run`, after the request was built on the caller's.
- **Outer-loop agents see metadata and usage around the request, and output only through a `report` they define.** `config.outer_loop_agent` (`Squishling::OuterLoopAgent`) wraps each
  provider request (`LLMClient#ask`/`#judge`) on the thread that makes it, so a sample's outer-loop agent runs on its worker
  thread. The `OuterLoopAgent::Call` it receives holds label, purpose (the fully rendered system prompt, so as sensitive as the
  prompt itself), harness, `handed_off` (whether `squish!`, a `squish_rescue`, or a
  rejected hardened return sent the call), role/sample, attempt/attempts, model/provider, and request type; the block's `yield` returns an
  `OuterLoopAgent::Usage` (token counts and model). Never
  inputs, context, or output (except an id the caller chose, in `call_id`/`request_id`, which a `call_id:` declaration
  may derive from an input): the outer-loop agent's return value is ignored and the real response goes to Squishling's own
  caller, so `around`'s `Call`/`Usage` never carry output, and output still leaves only through `InvalidOutputError#raw`,
  `squawk`, an agent's deliberate `report`, and an apprentice's `report:`. The
  `Call` also holds `call_id`/`request_id`/`apprentice`, and an outer-loop agent's optional `apprentice(review)` gets the hardened
  result (see the apprentice bullet), never the model's output. An optional `outcome(outcome)` gets an
  `OuterLoopAgent::Outcome` when the app calls `Squishling.record_outcome(chosen:, request_id:, call_id:, apprentice:, person:)`
  (what a person did with an apprentice call: exactly one of the request an apprentice's report named or the call id
  the app gave the call, the answer they chose, and
  the apprentice's result if the app kept it, as plain JSON data the app passed in on purpose, read the way any named
  input is (`Payload.jsonify` with `read_files: false`, no sanitizers: `to_squishling` is honoured; a non-plain
  object, a file (nothing is opened or read: a `Pathname` or IO is refused), a cycle, or
  nesting past 100 levels is refused, and each is held to `OuterLoopAgent::MAX_REPORTED_OUTPUT_BYTES`, 64KB of JSON, the
  same cap an exposure's `baseline_output` has; a mismatch's feedback `revised_output` over it is left out, with
  "too large to include" in the explanation); an invalid `request_id`
  (not a String of 1-255 characters without surrounding whitespace or control or invisible characters; a `call_id` is
  held to `CallId.validate`'s 1-250), naming neither or both, a nil
  `chosen`, an answer that fails the checks above, or a `person` that is not a String or Integer is a `ConfigurationError`
  (never echoing a value), raised on the caller's thread, and
  with no agent that defines `outcome` it is a no-op). Squishling keeps no state for it: the app keeps the id it names
  the call by (its own `call_id`, or the report's `request_id`), since a person acts later, often in another process.
  The Coolhand outer-loop agent sends it from its
  background worker as `creator_type: "human"` feedback with `chosen` as `revised_output` and `apprentice` as
  `original_output`, and no sentiment; `Testing::OuterLoopAgent` forwards it. An optional `invalid_output(rejection)` gets an
  `OuterLoopAgent::Rejection` for each response that failed the output check (request id, where it sat, and the
  `InvalidOutputError::Detail` messages that went back to the model, never the response; a `model_derived?` message
  can quote a key name the model chose, and a developer's own message whatever it interpolates); the Coolhand
  outer-loop agent sends each message as `dislike` feedback from one bounded background worker
  (`OuterLoopAgents::Coolhand.feedback_runner`, an `Apprentice::ThreadRunner` of one thread and at most 100 pending
  batches; extras are dropped and logged), unless `config.coolhand_rejection_feedback` is false (default true: Coolhand
  already receives the logged response, but these messages are a second copy of what it can quote). An optional `report(output:, metadata:, error:)` (checked at assignment to take keywords only, like
  the squawk hook) gets the very reports `squawk` gets (`Run::Reports`, one path, same metadata, same
  `squawk_on:` gate, the stopped call's final report once, on the thread that makes the report), after the squawk hook.
  Its `metadata` carries the sanitized `input` exactly as squawk's does (`around`'s `Call` still has no input).
  It is a destination for squawk's reports, not a second mechanism: `squawk: false` at any level (method, class,
  `config.squawk`) silences it too, so no output reaches an agent for a call that opted out, and an agent without
  `report` (the Coolhand one among them) is never sent output however squawk is set. It is called whether or not a
  squawk hook is set, since defining `report` is the deliberate opt-in. `Testing::OuterLoopAgent` forwards it.
  An outer-loop agent's own exceptions propagate unwrapped (`experiment_running?` included), except for an `experiment`
  raised while the call is failing and an `experiment_ended` (or the squawk sinks of its end report): those are logged
  by class and never raised. With `outer_loop_agent` nil, the Coolhand outer-loop agent is used when
  the `coolhand` gem is loaded and configured (no gem dependency, and it must never break a call it can't declare).
  Responsibilities are split: core calls an agent's optional hooks (`apprentice`, `outcome`, `invalid_output`, `report`,
  `experiment`, `experiment_ended`, `experiment_running?`) only when it defines them, and holds no rule of any one agent's backend (an
  experiment key Coolhand can't take is the Coolhand agent's to skip, not a core error). The Coolhand outer-loop agent is
  failsafe: it feature-detects each coolhand gem feature before using it, and anything the gem raises outside the
  request itself (in `with_context` before or after the request, `create_feedback`, `experiment_service`) is logged by
  class, never raised, so no Coolhand version, or none at all, changes what a call does. Only the explicit
  `outer_loop_agent = :coolhand` raises, when assigned, for a missing or too-old gem, and the opt-in
  `{ type: :coolhand, raise_errors: true }` (for development) raises once, at assignment, for any missing gem feature
  and, during calls, what it would otherwise log on the call's thread (never over the request's own error; the
  background worker logs at error level instead).
- **Harnesses don't add a second rescue path.** Every harness failure surfaces as `InvalidOutputError`
  (disagreements as its `DisagreementError` subclass, a spent budget as `BudgetExhaustedError`) or `LLMError`, so `squish_fallback` stays the only fallback.
- **`squish_rescue` is `squish!` from a rescue, not a fallback.** It rescues only the errors it declares, only while
  the implementation runs (`Router.run_ruby`, where `NotImplementedError` is rescued too), and hands off through
  `Router.hand_off`, so the cause chain, `squish_fallback`, and the "only from the implementation phase" rule are those of
  `squish!`. An error from `squish_when`, the LLM path, or the same call's `squish_fallback` is never rescued, and
  an error already handed off (`frame.handed_off`) propagates. Only `StandardError` classes can be declared, and a
  `Squishling::Error` is never rescued (a `ConfigurationError` must not reach the LLM or a fallback), nor is a
  `Testing::Error`, even under a declared `StandardError`. Its options are checked at declaration through
  `Definition#for_call`, and `Squishling.verify` checks each declaration's resolved escalation, params, adapters, and
  harness. The rescued error goes to the provider as class and message, like any exception in context (see
  "Only named context leaves the process"), and a declared `StandardError` sends the error of any library the
  method calls.
- **Built-ins and custom harnesses share one interface.** `:escalation`, `:squishsum`, and `:judged_squishsum` are
  `Harness::Base` subclasses written against `Run`, and custom harnesses are registered in the same mutex-guarded
  `Harness::Registry`. A harness's return value must be a typed result its `Run` produced (`Invoker#accepted`), so
  validation can't be skipped. Options are validated when the harness is declared, before any request. Don't give the
  built-ins a private path that custom harnesses can't use.
- **Test support is opt-in and framework-free.** `squishling/testing` is never required by `lib/squishling.rb`, adds no
  runtime dependency, and needs no test framework or mocking library (the Minitest and RSpec mixins only call the
  host's `flunk` / raise RSpec's failure). It is a real `Adapter::Base` installed through `config.adapter` (and a
  `Testing::OuterLoopAgent` that tells it the role/sample/attempt), so it follows the adapter contract rather than patching
  any provider SDK. Its stand-ins must stay honest: `stub_result` builds results through the method's schema, and the
  re-ask/escalation parsing reads `Run::Messages`, the one source of those texts. Its errors (`UnscriptedRequestError`,
  `ProviderCallError`, `SetupError`) are not `Squishling::Error`s, so a `squish_fallback` can't absorb them.
  `Testing.reset!` restores only what the helpers changed. An apprentice's shadow runs go through the same scripted
  adapter (`script.apprentice` only narrows which rule answers); `disable_apprentice!` sets the real
  `config.apprentice_enabled`, and `with_apprentice` listens through `config.apprentice_listener` (Testing only),
  told after the class's own report hook, never instead of it.

## Input handling (LangSec)

Squishling follows [language-theoretic security](https://langsec.org) (LangSec) wherever it reads text it doesn't
control: a model's reply, a provider's response or error body, and configuration. The rationale, what is
enforced where, and the known exceptions are in [`docs/security.md`](docs/security.md). Flag any change that breaks one
of these, same as a design invariant. Where the code doesn't meet a rule yet, the gap is a tracked issue in that doc's
"Limits and known exceptions" table, and closing it is a welcome change, not a violation:

- **Recognize fully, then process.** Text is parsed, validated against the schema, and typed (`OutputCheck`, `Schema`)
  before any developer code (`squish_validate`, field `validate:` rules, a hardened-path comparison) sees it. No
  shotgun parsers: never validate and act in one pass, and never act on a partly checked value.
- **Model text is data, never code.** No `eval`, `instance_eval`, `class_eval`, `constantize`/`const_get`,
  `Marshal.load`, or `YAML.load` on text from a reply, a provider, or the environment. The only dynamic evaluation in
  `lib/` is the developer's own DSL blocks and procs, named in `docs/security.md`.
- **Reject, don't repair.** Anything outside the documented grammar is invalid output, not fixed up. A leniency (for
  example tolerating a markdown code fence) is opt-in, off by default, visible when used, and listed under
  "Limits and known exceptions" in `docs/security.md`.
- **One reading of the bytes.** No parser differentials: between the hardened and LLM paths, between `json` versions
  (a behavior the schema relies on is pinned by the gemspec and a spec), or between the schema sent to a provider and
  the one checked locally. A new parser, normalizer, or schema keyword gets a spec showing both readers agree.
- **Bound every recognizer.** Size, nesting depth, and time (a regexp that runs on untrusted text carries a timeout);
  when a bound is hit the call fails closed, as invalid output or a non-retried error that names the limit.
- **Least power.** Use the weakest grammar that says what is needed (strict JSON Schema, not free text or a
  programmable format). A keyword, option, or hook that would widen what can be accepted needs a reason.
- **Errors carry positions and schema paths, never values** (see the output invariant above). A new message,
  log line, or error `cause` from text we read follows the same rule.
- **Say where new input is recognized.** A change that accepts untrusted text somewhere new (an adapter, a
  `to_squishling` hook, an environment variable) states the grammar it accepts and where it is recognized, in the PR
  description.
- **Keep the doc true.** A change to what is recognized, tolerated, or bounded updates `docs/security.md` in the same PR,
  and a known gap is tracked as a GitHub issue that the doc links.

The limit is stated, not hidden: a reply can satisfy the schema and still carry an injected instruction in a free-text
field, and the provider's model is the consumer of everything Squishling sends. Don't claim the output schema makes
either safe.

## Public API

The public surface is `Squishling.configure`/`config`/`reset_config!`, the adapter plugin point (`config.adapter` (an adapter, or a list of candidates), the `SQUISHLING_ADAPTER` environment variable,
`Squishling.register_adapter`/`adapters`/`reset_adapters!`, `Squishling::Adapter::Base` (`complete`, the optional
`available?`/`judgments?`/`judge`/`images?`/`capture_context`/`with_context`, the `http_failure` (with its `retry_after:`)/`context_length?`
classification helpers, `Adapter::MissingGemError`, `media_types(step)`, and the `sanitized_cause` helper with its `Adapter::ProviderFailure`), `Adapter::Request`
(with `cache`, a Hash that may carry Squishling's own `scope:` key, and `adapter`), `Adapter::Response`, `Squishling::Image` (`new`/`from_path`/`from_url(url, media_type:)`, and what an
adapter reads: `data`, `media_type`, `url`/`url?`, `detail`, `data_uri`, `filename`, `bytesize`, and `Image::MEDIA_TYPES`)
and `Squishling::Document` (`data`, `media_type`, `data_uri`, `filename`, `bytesize`, and `Document::MEDIA_TYPES`) with the
content parts they put in a message, and the built-in `Adapters::RubyLLM` and `Adapters::OpenAICompatible` with their options), the
`include Squishling` DSL
(`validate:` on a top-level `output_schema` field, with `Squishling::FieldValidation` for a prebuilt schema class
to opt in, and `Schema#field_validators`; `squishling` — including its
`model:`/`escalation:` (steps with `model:`, `attempts:`, `priority:`, `rotate:`, `provider:`, `adapter:`, `params:`,
`cache:`, `forward_rejected:`, `retry_temperature:`, `include_when:`)/`provider:`/`params:`/`cache:`/
`harness:` (`type:`, `compare:`, `judge:` (a step, plus `type: :chat | :judgment` and `min_confidence:`),
`judge_instructions:`)/`append_to_purpose:`/`squawk:`/`squawk_on:` options — `purpose`, `append_to_purpose`,
`output_schema`, `squish_when` (stackable; takes a block, guards, or `false`; `squish`'s `when:` takes one, an Array, or `false`),
`Squishling::Guards` (`unrecognized_lines`, `unknown_keys`, `violates`, `unexpected_type`), `squish_context`, `squish` (including `validate:`/`cache:`/`harness:`/`squawk:`/
`squawk_on:`),
`squish_validate` (including `both_paths:`), `squish_sanitize` (and `squish`'s `sanitize:`; a sanitizer is a callable taking the keywords `value:`,
`path:` and `reject:`), `squish_fallback`, `squish_rescue` (`as:` and the
options of `squish!`), `result`/`squishling_result`, the `to_squishling` hook an argument's class may define, `squish!`
(including
`model:`/`escalation:`/`cache:`/`harness:`), and the `max_total_output_tokens:`/`max_total_input_tokens:` options of
`squishling`, `squish`, and `squish!`, and the `apprentice_mode:` option (`when:`, `compare:`, `key:`, `report:`,
`report_baseline_output:`, `goal:`) of `squishling` and `squish`), `Squishling::Configuration` options (including `adapters`, `default_harness`, `validate_both_paths`, `failure_context`, `failure_context_max_result_chars`,
`failure_context_max_messages`, `apprentice_report`,
`apprentice_runner`, `apprentice_report_baseline_output`, `apprentice_enabled`, `experiments_enabled`, `coolhand_rejection_feedback`,
`default_cache`, `budget_counts_cache_reads`, `sanitizer`, `max_files`, `max_file_bytes`, `max_total_file_bytes`,
`default_max_total_output_tokens`/`default_max_total_input_tokens`, `outer_loop_agent` (`nil`, `false`, `:coolhand` for
`Squishling::OuterLoopAgents::Coolhand`, `{ type: :coolhand, raise_errors: }`, or your own), `squawk_on`, and `squawk`, whose
`output:`/`metadata:`/`error:` keywords are public), `Squishling::OuterLoopAgent::Call` (with `adapter`, `call_id`, `request_id`, `apprentice`, `experiment`, `arm`, `fingerprint`)/`Usage`
(with `cache_read_tokens`/`cache_write_tokens`)/`Rejection` (for an outer-loop agent's optional `invalid_output`), an outer-loop agent's optional `report` (with `squawk`'s
`output:`/`metadata:`/`error:` keywords),
`Squishling::Harness::DEFAULT_JUDGE_INSTRUCTIONS`, `squish_failure_context` with `Squishling::FailureContext::NOTE`/`GUARD_NOTE`
(and `Testing::Request#hardened_failure_messages`/`hardened_failure_result`), result objects (`squished?`, `to_h`, `[]`), and the error classes
(including `InvalidOutputError#error_details` (`InvalidOutputError::Detail`: `message`, `source`,
`model_derived?`), `InvalidOutputError#models`, `DisagreementError#candidates`/`verdict`/`reason`,
`RequestRejectedError#provider_status`/`provider_code`, `BudgetExhaustedError#limit`/`max`/`used`, `RateLimitError#retry_after`, `InputRejectedError#rejections` (with `Rejection#path`/`message`), and
`VerificationError#report`/`problems`). The apprentice surface is public too: `Squishling::Apprentice.drain`, `Apprentice::ThreadRunner` (`size:`,
`max_queue:`, `name:`, `call`, `drain`, `pending`), `Apprentice::Review`, an outer-loop agent's optional `apprentice(review)`, `Squishling.record_outcome` (`chosen:`,
`request_id:` or `call_id:`, `apprentice:`, `person:`) with an outer-loop agent's optional `outcome(outcome)` and `OuterLoopAgent::Outcome`, the
report hook's keywords (`ruby:`, `llm:`, `match:`, `outcome:` with `Apprentice::OUTCOMES`, `error:`, `inputs:`, `metadata:`), and the squawk `metadata` keys
`call_id:`/`apprentice:`. Call ids are public too: `Squishling.with_call_id` (with the `CallId::Handle` it yields: `call_id`, `accepted_request_id`) and the `call_id:` option of `squishling`
and `squish`. The experiment surface is public too: `squish_experiment` (`on:`, `goal:`) and its block (`hypothesis` with
`lowers:`/`raises:`/`holds:`, `window` with `starts_at:`/`ends_at:`/`squawk_on_end:`, `split_by`, `challenger` with
`traffic_percent:`, the `squish!` keys, `adapter:`, `squish:`, `implementation:`, `revert_on:`, `arguments:`, and
`output_schema_override` with the schema DSL), `Experiment::Hypothesis`, an outer-loop agent's optional
`experiment(exposure)`, `experiment_ended(ending)`, and `experiment_running?(key, fingerprint)` with
`OuterLoopAgent::Exposure`/`ExposureFacts`/`ExperimentEnd`,
`CallId::Handle#experiment`/`arm`, the squawk `metadata` keys `experiment:`/`arm:`/`fingerprint:`/`rescued:`/
`experiment_ended:`, and the payloads the Coolhand outer-loop agent sends (docs/coolhand.md#experiments). The
verification surface is public too: `Squishling.verify`/`verify!`/
`squished_classes`, `Squishling::Verification::Report`/`Problem` (with `Report#warnings`), the `squishling:verify` rake task, and the
`be_squishling_valid` matcher (`require "squishling/rspec"`). The custom-harness plugin point is public too:
`Squishling.register_harness`/`harnesses`/`reset_harnesses!`, `Squishling::Harness::Base` (`option` and its types,
`call(run, **options)`, `validate_options!`), the `Squishling::Run` primitives a harness gets (`receiver`, `inputs`,
`label`, `steps`, `stages`, `stage`, `escalate`, `samples`, `judge`, `agree?`, `log`) with
`Squishling::Judge::Verdict`, and the squawk `metadata` keys `role:`/`sample:`/`repeated:`/`stopped:`. The opt-in test
support is public too: `Squishling::Testing` (`install`, `forbid_provider_calls!`, `no_llm_call`, `reset!`,
`stub_result`/`stub_error`, `validate`/`fallback_for`/`preview`, `valid_reply_for`/`invalid_reply_for`,
`capture_squawk`/`with_squawk`, `disable_apprentice!`/`without_apprentice`/`capture_apprentice`/`with_apprentice` with
`ApprenticeCapture`, `with_challenger`/`with_champion`), its script DSL (`step` (with `arm:`)/`sample`/`judge`/`apprentice`, `reply`/`fail`/`once`, `Reply`),
`Testing::Adapter#requests`/`conversations`/`requests_for` (with `apprentice:` and `arm:`) with `Testing::Request` (with `adapter`, selectable with
`step(adapter:)`, `images`, `documents`, `apprentice?`, and `arm`), and the `Testing::Minitest` / `Testing::RSpec` mixins. Don't break it
without a clear migration path in the changelog.

## Changelog and versioning

Do not add `CHANGELOG.md` entries or bump `lib/squishling/version.rb` on feature/fix branches or in PRs. The
`/prep-release` skill is the sole owner of both — it writes changelog entries for the PRs actually shipping in
a release and bumps the version once, at release time.

Per-PR changelog edits create merge conflicts across concurrent branches for no benefit, since the entries get
rewritten from the final, user-approved set of merged PRs anyway. Leave `CHANGELOG.md` and `version.rb` alone
in your PR.

Releases publish to RubyGems via Trusted Publishing when a `vX.Y.Z` tag is pushed. Agents never create or push
tags, run `rake release`, or `gem push`. The one exception: `/finish-release`, invoked by the user, is the
sanctioned path for merging the release PR and pushing the release tag (it still never runs `rake release` or
`gem push`).

## Commits and PRs

Author commits and PRs as the local machine's GitHub user (whatever `git config user.name`/`user.email` and
`gh api user` report), never as Claude or any other agent. Don't add `Co-Authored-By: Claude` trailers or
"Generated with Claude Code" footers to commit messages or PR descriptions. A human owns every change, and a
single, accurate author makes it easy to track who is responsible for what.

## README and docs philosophy

The README is a landing page — install, quick start, what it supports, where to go next. Keep it scannable.
When in doubt, link rather than expand.

- **Config**: the basic `Squishling.configure` snippet belongs in the README. Model/provider resolution and
  every option go in `docs/configuration.md`.
- **Topics**: anything needing more than one code block gets its own `docs/<topic>.md` (routing, schemas,
  failure handling), linked from the README's Documentation section.
- **Discoverability (SEO / AEO).** Use full provider names ("OpenAI", "Anthropic Claude", "Google Gemini")
  in headings, the gemspec description, and supported-provider lists, so searches for "Ruby LLM structured
  output", "Ruby elastic software", or "RubyLLM schema validation" surface this gem.

## Review and release skills

- `/loop-review` (`.claude/skills/loop-review/SKILL.md`) — iterative review-and-fix of the current diff.
  **Always run it after building a feature or fix, before committing or pushing the branch** — don't wait to be
  asked. Report its result (clean or the remaining findings) along with the work.
- `/prep-release` (`.claude/skills/prep-release/SKILL.md`) — the release event: PR triage, merges,
  changelog/version, security red-team, live examples, release-prep PR.
