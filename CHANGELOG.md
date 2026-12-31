# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [0.12.0] - 2026-12-31

The hardened path becomes a draft the LLM can correct. With `both_paths`, a hardened return the schema or your
`squish_validate` rejects goes to the LLM with what it returned and what was wrong with it, and any call that reaches the
LLM because the hardened path failed it can tell the LLM why. One fix changes what a bare-keyword call sends. Read
**Changed** before upgrading: the LLM is now told why by default, and a method with no keyword parameters binds bare
keywords the way Ruby does.

### Added

- **Hold the hardened path to the output contract with `both_paths`.** `squish_validate(both_paths: true) { ... }` (one
  class) or `config.validate_both_paths = true` (every class, off by default) judges the hardened path's return by the
  same rules as the LLM's output: the schema, each field's `validate:` rules and `squish_validate`. A return they reject
  is handed to the LLM, which answers in the same result type, instead of raising `InvalidOutputError`. `both_paths: false`
  keeps a class to the LLM whatever the config says, and `both_paths:` with no block changes only the scope and keeps the
  check declared above. Not handed off: an error raised by your own `squish_validate`, a class with no purpose or no
  schema, or a call that already used `squish!`. An apprentice run doesn't shadow a handed-off call, and an outer-loop
  agent's `Call#handed_off` is `true` for one. See [When the hardened path fails](docs/failures.md#when-the-hardened-path-fails).
  (#275)
- **The LLM is told why the hardened path failed it.** A call that reaches the LLM because a hardened return was
  rejected, or a built-in `squish_when` guard sent it, now carries `hardened_failure_messages` (and, for a rejected
  return, `hardened_failure_result`, the draft as JSON data) ahead of the input, in the first user message and never the
  system prompt, so prompt caching is unchanged. A built-in guard names the input it distrusts and why in general terms,
  never the input's value; a `squish_when` block or callable of your own sends nothing. Both keys pass through your
  sanitizers and never reach a judge. `squish_failure_context false` (one class) or `config.failure_context = false` turns
  it off, and a class's setting beats the configuration's. `config.failure_context_max_result_chars` (4,000) and
  `config.failure_context_max_messages` (20) cap how much is sent, and each message is cut at 500 characters. In tests, `Testing::Request#hardened_failure_messages`
  and `#hardened_failure_result` read it back. See
  [What the LLM is told about the failure](docs/failures.md#what-the-llm-is-told-about-the-failure-squish_failure_context).
  (#275)

### Changed

- **The LLM is told why a built-in guard routed a call, by default.** A call a built-in guard (`Guards.unrecognized_lines`,
  `.unknown_keys`, `.violates`, `.unexpected_type`) sends to the LLM now carries a short note and one
  `hardened_failure_messages` entry naming the input and what the guard objected to, never its value. It changes the first
  user message of those calls, though not the system prompt or its cache. To keep the plain input, set
  `squish_failure_context false` for a class or `config.failure_context = false`. (#275)
- **`squish_validate` and field `validate:` rules run on a hardened return only under `both_paths`.** Nothing changes
  unless you opt in; the documentation now says so, and says a `squish_fallback` return never runs them. (#275)
- **Bare keywords bind to the positional Hash Ruby passes.** A method with no keyword parameters receives `call(a: 1)`
  as one trailing positional Hash, and Squishling used to merge those keywords into the inputs under their own names, so
  `call(a: 1)` and `call({ a: 1 })` sent different inputs to a `def call(opts)` method, an input hook that required
  `opts:` raised, and a keyword could overwrite a positional of the same name. When the method takes positionals and
  declares no `key`, `keyreq` or `keyrest` parameter, the keywords now go back into a trailing Hash before binding, and a
  splat, or a required tail after one, gets it the way Ruby gives it. Methods that declare keywords, take no positionals
  (`def call`) or refuse them (`**nil`) are unchanged. (#277, thanks @vishalhabib99)

  Upgrading: `def call(text)` called as `call(text: "x")` used to send `{"text": "x"}` and now sends
  `{"text": {"text": "x"}}`, because that is what Ruby passes; a stub with no real implementation body is bound the same
  way if it declares the positional. `squishling_preview`, `squishling_validate` and `squishling_fallback_for` bind the
  same way, so for a method with only positional parameters pass `args: ["x"]` instead of `text: "x"`.

### Thanks

- Welcome and thank you to @vishalhabib99, whose first contribution to Squishling, #277, makes bare keywords bind to
  the positional Hash Ruby passes.

## [0.11.1] - 2026-12-29

Two fixes. An experiment's challenger is now sent the shared definitions it redeclares instead of the champion's, and a
raw schema can no longer slip a non-strict object past the strictness check with a `+` in a `$ref`. No upgrade action is
needed unless an override already uses `define` or a raw schema is refused at load; read **Fixed** if so.

### Fixed

- **An experiment override applies the shared definitions it redeclares.** A challenger's `output_schema_override` copied
  only its fields into the method's schema, so a field that pointed at a shared definition (`define(:level)`, used with
  `of: :level`) kept the champion's rules. The model was sent those rules, a valid challenger answer was rejected and cost
  a second request, and a type change behind the reference went unnoticed. `Schema#with_overrides` now brings along the
  definitions the redeclared fields use: a definition the challenger changes is added under a new name (`level_redeclared`)
  and the redeclared fields point at it, fields you didn't redeclare keep the champion's definition, and an unchanged
  definition is not added again. Types are compared through references, so `define(:level) { integer }` in place of a
  string is refused like an inline type change, while a field that is inline on one side and shared on the other is
  accepted when the type is the same. A changed definition that has an `$anchor` or `$id` is refused, since the schema
  would then name two places the same. (#261, thanks @yorzi)

  Upgrading: an override that uses `define` gets a new [fingerprint](docs/experiments.md) (fingerprints of other overrides
  don't change), and the declaration sent to Coolhand includes the definitions declared in the override. An override whose
  definition changes a type used to load and be ignored; it now raises `ConfigurationError` when the class loads. As with
  inline fields, listing a definition's fields in another order counts as a type change. A `given` at the top level of an
  override is still dropped without a message.

- **A raw schema's `$ref` is checked where json_schemer reads it.** The strictness check decoded a `$ref` pointer
  differently from the validator, which reads a `+` as a space, so a raw Hash schema could point a `$ref` such as
  `#/x-ext/a+b` at a non-strict object (no `additionalProperties: false`, keys not all required) the check never
  reached. That object was sent to the provider as it was and its extra keys passed local validation. The check now
  decodes a pointer the way the validator does, so such a schema is refused with a `ConfigurationError` naming the JSON
  path. Only a hand-written raw schema that spells a `$ref` with `+` was affected; the schema DSL never does.

### Internal

- Dependency bumps (development only): `ruby_llm` 2.3 (#270) and `webmock` 6.0 (#271).

### Thanks

- Thank you to @yorzi for #261 (an experiment override applies the shared definitions it redeclares).

## [0.11.0] - 2026-12-29

Routing to the LLM gets explicit and composable. `squish_when` now stacks, takes a block or built-in guards, and four
guards cover the common ways a hardened path meets input it was never written for. Raw schemas are checked more
thoroughly when they are built. Read **Changed** before upgrading: two `squish_when` lines in one class used to mean the
last one won, and now both apply.

### Added

- **Guards for the hardened path.** `Squishling::Guards` has four built-in guards, each reading one named input and
  failing closed when that input is missing or can't be read, so the call goes to the LLM rather than to code that never
  saw anything like it:
  - `Guards.unrecognized_lines(input, known:)`: a non-blank line of a String matches none of the `known` patterns
    (`known:` is a Regexp, an Array of them, or a Hash of name to Regexp, so a parser's own table can be shared).
  - `Guards.unknown_keys(input, known:)`: a Hash has a key that isn't in `known`.
  - `Guards.violates(input, allowed:)`: the value isn't in an Array, Set, or Range of `allowed` ones.
  - `Guards.unexpected_type(input, *types)`: the value isn't an instance of any of the types.

  The debug log names the guard that sent a call to the LLM (`InvoiceParser#call -> LLM (guard: unrecognized_lines
  :document)`), never the input, and `Squishling.verify` checks each guard, including that the input it reads is an input
  of the method, without running it. Each `known:` pattern is held as a copy with a one-second timeout
  (`Guards::MATCH_TIMEOUT`, or a shorter `Regexp.timeout`, unless it has its own), so one hostile line can't hold a
  backtracking pattern for longer than that: one that runs out of time sends the call to the LLM and logs a warning
  naming the guard, never the line. A guard of your own is any callable that takes the method's inputs as keywords. See
  [Guarding a hardened path](docs/routing.md#guarding-a-hardened-path). (#268, thanks @qizwiz for #264)

### Changed

- **`squish_when` stacks, and takes a block, guards, or `false`.** Two `squish_when` declarations in one class now both
  apply, in declaration order, and the first truthy one routes the call to the LLM. Across classes the nearest class that
  declares any guard replaces its parent's whole set, and `squish_when false` clears it for that class and its
  subclasses. Per method, `squish ... when:` takes a callable, an Array of them, or `false`. **Migration:** a class with
  two `squish_when` lines used to run only the last one; if you relied on that, delete the one you don't want, or write
  `squish_when false` first to clear what a parent class declared. A bare `squish_when` or `squish_when []` (no block,
  no guard) now raises `ConfigurationError`; use `false` to clear. A `when:` that isn't callable now raises
  `ConfigurationError` where it is declared, where `Squishling.verify` used to report it. (#268)
- **A raw schema keyword of the wrong shape is a `ConfigurationError` when the schema is built.** `prefixItems: "x"`,
  `properties: "x"`, `$defs: "x"`, `anyOf: "x"`, `allOf: "x"` and `patternProperties: "x"` used to raise a bare
  `NoMethodError` from json_schemer; `items: 5`, `not: 5`, `required: "x"`, `enum: "x"`, `minItems: "x"` and others
  built, then failed on the first reply, after its request was paid for; and `properties: []` was reported only by
  `Squishling.verify`. Now one `ConfigurationError` names every offending JSON path (`#/properties/tags/prefixItems must
  be a list of schemas`), never a value, and `Squishling.verify` reports it too. Boolean schemas, the older drafts' list
  form of `items`, draft 4's boolean `exclusiveMinimum`/`exclusiveMaximum`, properties named after keywords, and data
  under `enum`/`const`/`default`/`examples`/extension keywords are accepted as before. **Migration:** a raw schema that
  only worked because a malformed keyword was never read now raises when the class loads; fix the keyword. See
  [Schemas](docs/schemas.md#keywords-must-hold-the-right-kind-of-value). (#252)
- **More property names are reserved on a result.** `respond_to?`, `to_squishling`, `to_json`, `as_json`, `to_yaml`,
  `encode_with`, `init_with`, `marshal_dump`, `marshal_load` and `_dump` can no longer be an `output_schema` field name:
  a member of that name is called in place of the hook, so `JSON.generate(result)` raised or returned the field's value
  alone, a result passed back in as an input was replaced by that field's value (`to_squishling`), and YAML and Marshal
  dumps broke. A schema that uses one now raises `ConfigurationError` when it is built, naming the field; rename it
  (`to_json` to `json`). See [Schemas](docs/schemas.md#typed-results).

### Internal

- Docs: a plain `http(s)` `URI` argument with an image extension carries the same RubyLLM-adapter download risk as
  `Image.from_url`, so [Inputs](docs/inputs.md), [Images](docs/images.md#untrusted-urls-and-paths) and
  [Adapters](docs/adapters.md#known-risk-the-rubyllm-adapter-downloads-some-image-urls-itself) now say so (tracked in #134).
- Docs and comments call the path that runs no model the "hardened path" (it was "Ruby path" and "deterministic path"
  among five names); prose only, no behavior change. (#267)
- The Ruby reference spec, the translation guide, and a language switcher on the explainer: design documents for bringing
  Squishling's DSL to other languages (`docs/spec/`). No library code. The reference spec's routing rows now describe
  stackable guards.
- `herb` 0.12.0 (in #268), which clears bundler-audit advisory GHSA-6jg4-2m63-p9xr; it is a development-only dependency
  of `exhale`.
- Dependency bumps: `ruby/setup-ruby` 1.351.0 (#269) and `actions/upload-pages-artifact` 5.0.1 (#262).

### Thanks

- Welcome and thank you to @qizwiz, whose first contribution to Squishling, #264, proposed a test helper that finds the
  text a hardened path skips. It wasn't merged, but it started the discussion that became #268's stackable `squish_when`
  and built-in guards.

## [0.10.1] - 2026-12-20

A patch release of fixes to how results are typed and how edge-case inputs are checked, plus two behavior changes to read
before upgrading: an object in a `tuple`'s first positions is now a typed result, not a Hash, and a few more method names
(`equal?`, `to_str`, `to_ary`, …) can't be a result field.

### Changed

- **A `tuple`'s first positions are typed by their own schema.** Before, the result builder typed every element of a tuple
  with `of:` (`prefixItems` with `items`) by `items`, so an object in a first position that had passed validation was
  rebuilt with the fields of the rest: its own fields were dropped and the others were `nil`, on both paths and without an
  error. Now each first position is typed by its own schema and the rest by `items`, whether or not the tuple has `of:`. An
  object in a first position is a typed result like any nested object (`row.city`, `row[:city]`, symbol keys in `to_h`, the
  same class from the Ruby path and the LLM path). **Migration:** an object in a first position used to be a plain Hash with
  String keys when the rest was a scalar (`tuple :event, of: :string`) or the tuple had no `of:`; code that calls Hash
  methods on it (`fetch`, `["key"]`) needs `to_h` first. A reserved or invalid property name, or a raw schema with
  `properties` and no `type: "object"`, inside a tuple's first positions now raises `ConfigurationError` when the schema is
  built (and `Squishling.verify` reports it): rename the field or add the type. Not changed: older drafts that don't know
  `prefixItems`, array-form `items` of an older draft, and unions with several non-null branches stay untyped. See
  [Schemas](docs/schemas.md#typed-results). (#238, thanks @yorzi)
- **More property names are reserved on a result.** `equal?`, `!`, `!=`, `instance_of?`, `to_ary`, `to_str`, `to_hash` and
  `to_proc` can no longer be an `output_schema` field name: a result with such a member broke when it was passed back in as
  an input (`equal?` raised a bare `ArgumentError`), and the implicit conversions change how Ruby treats the result. A
  schema that uses one now raises `ConfigurationError` when it is built, naming the field; rename it (`to_str` to
  `text`). See [Schemas](docs/schemas.md#typed-results).

### Fixed

- An `integer` field is an Integer when an adapter returns a parsed Hash with Symbol keys (custom adapters and scripted
  replies in tests), as it already was for String keys: the reply passed validation but kept `3.0`. A `number` field keeps
  its Float, and the reply itself is not changed. (#244, thanks @yorzi)
- `Squishling.record_outcome`'s `person:` is converted to UTF-8 before it is checked, so a String with non-ASCII bytes in
  another encoding (a binary UUID, ISO-8859-1 text) is accepted as text or raises the documented `ConfigurationError`,
  never Ruby's `Encoding::CompatibilityError`. A binary String is read as UTF-8 bytes, so pass a binary UUID in its text
  form. See [Apprentice mode](docs/apprentice.md#reporting-what-a-person-did). (#242, thanks @yorzi)
- An experiment's check that a `squish!` call's own `params:` replace everything the challenger changes compares the names
  as the request does, so `"temperature"` and `:temperature` are the same param. Before, such a call counted as part of the
  experiment: a failure sent the identical request twice, went to the champion before `squish_fallback`, and was recorded as
  a loss for the challenger. (#240, thanks @yorzi)
- A `squish!` hand-off no longer fails the call when the experiment's challenger was declared with `params: nil`: the
  check that `squish!`'s own `params:` replace everything the challenger changes reads a nil as no params, instead of
  raising `ConfigurationError`.
- `Schema#field_validators` no longer raises `WeakRef::RefError` when GC collects a schema's class (or an experiment
  challenger's override class) between the liveness check and the read; a collected class reads as no rules. (#249)

### Internal

- Dependency bumps: webmock 5.1 (#248) and `ruby/setup-ruby` 1.349.0 (#247).
- The redeclared-field experiment spec keeps its schema class alive, so it no longer fails at random under GC. (#245, thanks @yorzi)
- The README's "Bring your own adapter" entry links the `squishling-apple_fm` adapter, for local development and testing
  with no API key. (#246)

### Thanks

- Thank you to @yorzi for #238 (a `tuple`'s first positions are typed by their own schema), #244 (integer fields in
  Symbol-keyed replies), #242 (UTF-8 conversion of an outcome's `person:`), #240 (experiment handoff compares params by
  their normalized names) and #245 (a flaky experiment spec).

## [0.10.0] - 2026-12-11

Apprentice mode grows up. A shadow run is now tagged as an arm of its own, can classify how the two answers disagree,
reaches Coolhand as a paired exposure with latency, tokens and both answers, can state the goal it serves, and can learn
from what a person actually chose (`Squishling.record_outcome`). Experiments gain `goal:` and a challenger can transform
one argument's value for its traffic share. Output validation gets stricter: `pattern` now anchors the whole string, raw
Hash schemas must be strict, and an `integer` field is an Integer. Read **Changed** before upgrading: those three can
refuse a schema or a reply that worked before, an apprentice now sends the Ruby result (`baseline_output`) on every shadow
run by default, `record_outcome`'s answers are checked and capped, a custom harness's judgment judge can no longer set
`state` or `questions`, and the RubyLLM adapter classifies more local failures as `ConfigurationError`.

### Added

- `Squishling.record_outcome(chosen:, request_id: nil, call_id: nil, apprentice: nil, person: nil)` reports what a person
  did with an apprentice call. An agreement rate can't say which answer was right; what a person chose can. Exactly one of
  `request_id:` (from the report's `metadata[:request_id]`) or `call_id:` (the id you gave the call) names the call. An
  outer-loop agent receives it through an optional `outcome(outcome)` hook (`OuterLoopAgent::Outcome`), and it does nothing
  when no agent defines one. Bad arguments raise `ConfigurationError` on the caller's thread with messages that never echo
  a value. The Coolhand agent sends it from its background worker as `creator_type: "human"` feedback (`chosen` as
  `revised_output`, `apprentice` as `original_output`, `client_unique_id` set to the request or call id). The `call_id:`
  form relies on Coolhand's server resolving a call id to the apprentice's accepted request; `request_id:` works on any
  server. `Testing::OuterLoopAgent` forwards it. Squishling keeps no state, so keep whichever id you use. See
  [Apprentice mode](docs/apprentice.md#reporting-what-a-person-did) and [Coolhand](docs/coolhand.md#reporting-what-a-person-did). (#220)
- `apprentice_mode:` takes an optional `key:`, a Proc that extracts the answer from a typed result, and each shadow run
  then gets an `outcome` from `Squishling::Apprentice::OUTCOMES`: `:same`, `:both_empty`, `:baseline_only`,
  `:apprentice_only`, `:different` or `:apprentice_error`. "The model found an answer where Ruby found none" is a coverage
  gain and "they picked different answers" is an error, and the two call for different actions. Without `compare:`, `key:`
  decides `match:`; with both, `compare:` decides `match:` and `key:` only the outcome. The report hook gets an `outcome:`
  keyword (hooks get only the keywords they declare), and `Testing::ApprenticeCapture::Report` an `outcome`. A raising
  `key:` is absorbed like a raising `compare:`: it goes to `error:` and the caller still gets the Ruby result.
  `Squishling.verify` checks the shape of `key:`. (#211)
- The Coolhand agent reports each apprentice shadow run as a paired exposure of a shadow test, with a coolhand gem that has
  `Coolhand.experiment_service`: one `experiment.registered` per process and fingerprint (`traffic_mode: "shadow"`, a
  code baseline, the apprentice's settings) and one `experiment.exposure` per shadow run, carrying `match`, `outcome`,
  `latency_ms`, `baseline_latency_ms`, the class (never the message) of any `error`, `tokens` and `attempts`. A failed run is
  sent with `match: null`; a `when:` skip sends nothing, and the like/dislike feedback is still sent, so an older server keeps
  working. `Apprentice::Review` gains `outcome`, `experiment`, `fingerprint`, `settings`, `request_ids`, `latency_ms`,
  `baseline_latency_ms`, `tokens`, `occurred_at` and `report_baseline_output`, all defaulted. `config.apprentice_report_baseline_output = false`,
  or `apprentice_mode: { report_baseline_output: false }` on a class or method, keeps the Ruby result in the process. See
  [Coolhand](docs/coolhand.md#shadow-tests-paired-exposures). (#212)
- An apprentice's shadow requests are tagged like an experiment arm of their own: experiment `"Class#method:apprentice"`,
  arm `:apprentice`, and a 12-hex fingerprint of what the shadow run sends and how its output is checked. A served call of
  the same method carries no tag, so a workload's served and shadow traffic can finally be told apart. The tags reach
  `Call#experiment`/`arm`/`fingerprint`, `squawk` metadata, `Testing::Request#arm` (which can now be `:apprentice`) and the
  Coolhand agent's `with_context`; the `(apprentice)` workload description stays for older servers. (#210)
- `goal:` on `apprentice_mode:` and on `squish_experiment name, on:, goal:` states, in a sentence or two, what decision a
  test informs and what a mistake costs. It is checked when the class loads (valid text, not blank, at most 2,000
  characters), carried to outer-loop agents on `Exposure#goal` and `Apprentice::Review#goal`, and sent by the Coolhand agent
  as a top-level `goal` of `experiment.registered` for both split and shadow tests. It is not part of any fingerprint, so
  rewording it doesn't start a new test, and it goes to Coolhand's experiment advisor, so keep secrets out of it. (#215)
- A challenger takes `arguments:`, a Hash of argument name => Proc: on a call the challenger actually serves, each named
  argument's value is replaced by the Proc's return just before the request is built. It tests how an argument was derived
  upstream (say, a different text-extraction strategy for a scraped page) rather than how the call is made. The Proc is run
  on the receiver with the value and the inputs, like a field's `validate:` rule; the champion, and a reverted challenger's
  retry on the champion, see the original values. A key that names no argument of the method is a `ConfigurationError`
  when the class loads, or a `Squishling.verify` problem when the method isn't declared yet. It counts as a change for the
  "challenger changes nothing" guard and is part of the fingerprint. See [Experiments](docs/experiments.md). (#219)

### Changed

- **Behavior change:** with the Coolhand outer-loop agent and a coolhand gem that has `experiment_service`, every apprentice
  shadow run sends the Ruby result to Coolhand as the exposure's top-level `baseline_output`, matches included (over 64KB
  serialized it is dropped and `baseline_output_truncated: true` is sent instead). Before, the Ruby result left the
  process only as `revised_output` on a mismatch's feedback. Coolhand needs both paths' results to compare them, so this is
  on by default; the result is your method's output, which can be your users' data. To keep it in the process, set
  `config.apprentice_report_baseline_output = false`, or `apprentice_mode: { report_baseline_output: false }` on a class or
  method (a method's setting wins over its class's, and either over the config's). Where it is `false`, no exposure has
  `baseline_output`, a mismatch's feedback has no `revised_output`, and no outer-loop agent's review carries it. (#212)
- **Behavior change:** `run.judge` refuses `state` and `questions` in a `:judgment` judge's `params` when it resolves the
  judge, with the check a `:judged_squishsum` declaration already makes. A custom harness whose judgment judge set one of
  them worked as far as Squishling and RubyLLM were concerned and is now refused; remove the key, since Squishling sends the
  judgment's input itself. Chat judges are not limited by it. See [Harnesses](docs/harnesses.md). (#178, thanks @yorzi)

- **Behavior change:** a schema's `pattern` is validated as JSON Schema specifies, with ECMA-262 syntax, so `^` and `$`
  anchor the whole string and not each line. Before, Ruby's line anchors let a reply such as `"ok\nrm -rf /"` pass
  `^[a-z0-9-]+$` and reach your code as a typed result. A pattern that uses Ruby-only syntax (`\A`, `\z`, `\h`, inline
  flags like `(?i)`, possessive or atomic groups) is now a `ConfigurationError` when the schema is built, and a
  `Squishling.verify` problem, instead of failing on the first reply: write `^`/`$` for `\A`/`\z` and `[0-9a-fA-F]` for
  `\h`. Squishling applies no regex timeout, so keep patterns free of backreferences. See [Schemas](docs/schemas.md). (#233)
- **Behavior change:** a raw Hash `output_schema` must be strict, as the DSL's already is: every object schema that declares
  `properties` lists all of them in `required` and sets `additionalProperties: false`, at every level, including `$defs`,
  `items` and union branches. Before, a schema without them was accepted, `{}` and extra keys validated, and the typed
  result held `nil` in a field typed `integer`. It is now a `ConfigurationError` naming the JSON path, at declaration and
  in `Squishling.verify`. Add `required` and `additionalProperties: false`, and mark a field nullable instead of leaving it
  out of `required`. A bare `type: "object"` with no `properties` is still accepted. See [Schemas](docs/schemas.md). (#236)
- **Behavior change:** an `integer` field holds a Ruby `Integer` even when the reply or your Ruby method returns an integral
  Float (`3.0`, which JSON Schema accepts as an integer), on the LLM path, the Ruby path, `squish_fallback`, and an
  apprentice's shadow run. Before, `result.n` was `3.0`, which breaks array indexing, `even?`, database integer casts and
  serialization. A `number` field is unchanged, and a non-integral value is still invalid output. (#232)
- **Behavior change:** `Squishling.record_outcome` reads `chosen:` and `apprentice:` like any named input: `to_squishling`
  is honoured, and a non-plain object, a cycle, nesting past 100 levels, a file, `NaN` or text that isn't valid UTF-8 is a
  `ConfigurationError` that names the argument and never a value (before, `Object.new` became `"#<Object:0x...>"` and a
  deep or cyclic Array raised `SystemStackError`). Each is capped at 64 KB of JSON, and a larger answer is refused. A
  mismatch's feedback now leaves out a `revised_output` over the same 64 KB and says so in its explanation, as the
  exposure's `baseline_output` already did. `chosen:` and `apprentice:` are the app's own disclosure and are not withheld
  by `report_baseline_output: false`: do not pass what you would not send to Coolhand. See [Apprentice mode](docs/apprentice.md#reporting-what-a-person-did). (#231)
- **Behavior change:** the RubyLLM adapter raises `ConfigurationError`, never retried and never absorbed by
  `squish_fallback`, for what RubyLLM refuses while building a request: `UnsupportedAttachmentError` and
  `UnsupportedServerToolError` (no response), any `ArgumentError` RubyLLM raises (a Mistral `thinking: { budget: }`, a
  schema DeepSeek's chat can't enforce), and a certificate that doesn't verify, as the OpenAI-compatible adapter already
  did. Before, the first two were retryable `LLMError`s that a fallback could hide, and the third escaped as a bare
  `ArgumentError`. An `ArgumentError` from your own code still propagates unchanged. See [Failures](docs/failures.md). (#235)

### Fixed

- A challenger's `arguments:` transform can no longer fail a call the champion would have answered: when the input
  pipeline refuses the transformed value (a sanitizer's `InputRejectedError`, a non-plain object, nesting too deep) but
  accepts the original, the challenger reverts to the champion like any failing challenger, and an error the champion hits
  too still raises. The transform is given a copy of its argument, so `upcase!` or `<<` can't change the caller's object
  or the champion's retry. See [Experiments](docs/experiments.md). (#234)
- A shadow run no longer raises to the caller when the Ruby result is data JSON can't hold (a `NaN` from a method with no
  `output_schema`): the result is left out of the report instead. The caller still gets the Ruby result.
- `Squishling.record_outcome` holds `person:` to valid UTF-8 text of at most 250 characters with no control or invisible
  characters, raising `ConfigurationError` (never echoing it) instead of a bare `ArgumentError` or sending it on.
- The OpenAI-compatible adapter no longer puts the start of a non-JSON response body (`JSON::ParserError`'s message) or a
  garbled status line (`Net::HTTPBadResponse`) in an error's `cause`; the cause is now only the error's class.
- A file upload whose declared `content_type` isn't valid UTF-8 is read by its bytes or name instead of raising an
  `ArgumentError` from input handling.

### Internal

- Dependency bumps: webmock 4.3 (#206), `ruby/setup-ruby` 1.348.0 (#205) and the `coolhand` development dependency to
  `~> 0.15`, which the Coolhand specs and live examples run against.

### Thanks

- Thank you to @yorzi for #178 (a custom harness's judgment judge can no longer set the reserved `state` and `questions` params).

## [0.9.0] - 2026-12-07

Experiments: `squish_experiment` tests one change to a squished method (a model, a prompt, a harness, or which code
runs) against the method as declared, on a share of live traffic for a set window, and tags every request with its arm
so your outer-loop agent can judge it. The Coolhand agent can stop one early, and reserved provider params are now
matched without regard to letter case. Read **Changed** before upgrading: trailing required positional arguments are
bound as Ruby binds them, more provider param names are reserved, and an OpenAI-compatible timeout over 24 hours is
refused.

### Added

- `squish_experiment name, on: method do ... end`, a champion/challenger test of one change to a squished method on live
  traffic. A block declares a `hypothesis` (with `lowers:`, `raises:`, `holds:`), a `window` (`starts_at:`, `ends_at:`,
  `squawk_on_end:`), `split_by` (an input, or a Proc given the inputs), and one `challenger` (`traffic_percent:`, the
  `squish!` keys, `adapter:`, `squish:`, `implementation:`, `revert_on:`, and an `output_schema_override` that redeclares
  top-level fields with new rules). Calls are assigned to an arm by hashing the experiment's key and the unit into
  10,000 buckets, so there is no randomness and no stored state, and a ramp only moves units onto the challenger. Both
  arms return the method's one result type, validated the same way. A failing challenger reverts to the champion, and
  `config.experiments_enabled = false` is a kill switch. Squishling judges nothing and counts nothing: `squawk` metadata
  and an outer-loop agent's optional `experiment(exposure)` and `experiment_ended(ending)` hooks carry `experiment:`,
  `arm:`, `fingerprint:` and `rescued:`. A method uses an experiment or apprentice mode, never both. `Squishling.verify`
  checks every declaration. An experiment never fails a call: a unit that can't be bucketed (a nil one, a Float, an
  Array, an object, text that isn't valid) goes to the champion, untagged and unreported, with one warning per
  experiment naming only its class (a String of another encoding is converted to UTF-8 first), and an error from an
  agent's `experiment_ended` or a `squawk_on_end:` sink is logged by class and never reaches the call that closes the
  window (a `split_by` Proc's own exception, and an agent's `experiment_running?`, still propagate). A challenger that
  reverts on a `revert_on:` error reports only that error's class in `error_message`; a Squishling error keeps its
  message. Assignment is deterministic and unsalted, so see [Trust](docs/experiments.md#trust) for what a caller who
  controls the `split_by` input or the call id can do. See [Experiments](docs/experiments.md). (#181, #196, #197, #198)
- The Coolhand outer-loop agent tags an experiment's requests with its arm, sends a reverted challenger's loss as
  feedback, and reports each exposure, taking what it can from the installed `coolhand` gem. See
  [Coolhand](docs/coolhand.md#experiments). (#181)
- An outer-loop agent can define an optional `experiment_running?(key, fingerprint)` to stop an experiment before its
  window closes. Only an explicit `false` stops it: every call then gets the champion, untagged and unreported, and a
  warning is logged once per revision. An agent without the hook, or one that answers `true` or `nil`, changes nothing.
  The Coolhand agent answers it from coolhand 0.14's experiment status: an experiment (or the revision at this
  fingerprint) that is `concluded` or `cancelled` stops, a verdict reaching a process within about 90 seconds. It never
  makes a call wait (the answer is kept in memory and refreshed on a background worker), and a failed refresh never
  brings a stopped challenger back. See [Outer-loop agents](docs/outer-loop-agents.md#stopping-an-experiment-early).
  (#188)
- `Squishling::Testing` supports experiments: they are off under the fake adapter, `with_challenger` and `with_champion`
  force an arm, `script.step(arm:)` answers one arm's requests, and `Testing::Request#arm` and `requests_for(arm:)` read
  them. See [Testing](docs/testing.md#experiments). (#181)
- `examples/experiments_example.rb`, a live run of six experiment scenarios against OpenAI or Anthropic Claude, and
  three new scenarios in `examples/coolhand_example.rb`. (#186)

### Changed

- **Behavior change:** trailing required positional arguments are bound as Ruby binds them. In a method such as
  `def call(first, second = nil, *rest, last)`, the required `last` is reserved before the optional and the splat get
  their share, so the hooks, the provider input, and a hand-off to Ruby all agree on which value is which. Before, an
  optional or a splat took the surplus first, and the trailing required parameter could receive the wrong value, or
  none. A method with no required parameter after an optional or a splat is unaffected. (#190, thanks @yorzi)
- **Behavior change:** provider param names that Squishling owns are matched without regard to ASCII letter case, at the
  top level and inside the recognized containers (`Tools` and `Response_Format` now raise like `tools` and
  `response_format`, and `Cache_Control` like `cache_control`), a `ConfigurationError` naming the key as you spelled it.
  Other spellings, such as one that differs by a separator or by a non-ASCII letter, are still different keys. The
  reserved set also gains the OpenAI Responses keys `conversation`, `previous_response_id` and `prompt` (they pull
  server-held state or a stored prompt template into the request) and Anthropic Claude's legacy `output_format`. A
  param that used one of these spellings now raises, so move the setting to `purpose` or `output_schema`. See [Configuration](docs/configuration.md). (#187, thanks @yorzi)
- **Behavior change:** the OpenAI-compatible adapter's `open_timeout`, `read_timeout` and `total_timeout` must be positive
  and at most 86,400 seconds (24 hours), so a huge or infinite value fails when the adapter is built instead of as a bare
  `RangeError` on the first request. See [Adapters](docs/adapters.md). (#177, thanks @yorzi)

### Fixed

- `Squishling.verify` accepts a Ruby challenger for a pure LLM method. With `squish: false` it checks the method the
  challenger arm actually runs (its `implementation:`, else the method's own body), counting a named method that has a
  Ruby body whether public, protected, private, inherited or from a module. It also now flags an implemented method
  whose challenger names a pure LLM method as its `implementation:`, since that call would still be squished. (#192,
  thanks @yorzi)
- A provider param key spelled in another encoding, such as UTF-16 `"response_format"`, is read as UTF-8 before it is
  matched against the reserved names, so it can no longer slip past the check. A param key, at the top level or inside a
  recognized container such as `generationConfig`, that is neither a String nor a Symbol, or can't be converted to
  UTF-8, is a `ConfigurationError`, where an Integer key was a bare `NoMethodError`.
- A Ruby return value JSON can't represent (NaN, Infinity, a cycle, a duplicate key) is reported with fixed text. The
  JSON generator's own message can quote the whole value, which then reached the error, your error tracker and
  Coolhand.
- A negative token count from a provider no longer lowers an experiment exposure's `tokens`.
- The OpenAI-compatible adapter recognizes the OpenAI PDF endpoint whatever the case of the host in `base_url`, so
  `https://API.OPENAI.COM` takes documents as `https://api.openai.com` does. (#176, thanks @yorzi)
- The Coolhand outer-loop agent leaves a key Coolhand would reject undeclared (control or invisible characters,
  whitespace outside ASCII at an end, text that isn't valid UTF-8) instead of letting `Coolhand.with_context` raise and
  end the call, and still sends the request ID when it skips a declaration. (#179, #180, thanks @yorzi)
- The Coolhand outer-loop agent requires the `coolhand` gem unless `Coolhand.with_context` is already defined, as when the
  gem is installed from a path or git. (#188)

### Internal

- Dependency bumps: RuboCop 1.93 (#171), webmock 3.42 (#172), rubocop-rspec 3.11 (#169), `ruby/setup-ruby` 1.345.0
  (#170) and `rubygems/release-gem` 1.5.0 (#168). The `coolhand` development dependency is now `~> 0.14` (#186).
- Specs cover how a challenger's settings replace the champion's, window times, the verifier's experiment checks and
  the Coolhand agent's gem feature detection. (#199)
- A spec holds the Coolhand agent's copy of Coolhand's key rule to the real gem's `valid_key?`, so a tightening in
  Coolhand fails a spec instead of breaking a call. (#185)

### Thanks

- Thank you to @yorzi for #176 (the OpenAI PDF endpoint's host case), #177 (a cap on OpenAI-compatible timeouts), #179 and
  #180 (the Coolhand agent's request ID and key checks), #187 (case variants of reserved provider params), #190
  (trailing required positional arguments) and #192 (Ruby challengers in verification).

## [0.8.1] - 2026-11-30

A typed error for rate limits that moves on to the next model instead of retrying the same one, an adapter chosen from a
list of candidates or by `SQUISHLING_ADAPTER`, an outer-loop agent that can take `squawk`'s reports, and fixes from the
0.8.0 red-team: a cap on the files of one call, Hash keys that no longer show up in input errors, results typed through
chained and recursive `$ref`s, and every sample of a round reaching `squawk`. Read **Changed** before upgrading: a 429 no
longer spends a step's remaining attempts, a call sending more than 100 MB of files is refused, and a schema that loops
back on itself is now a `ConfigurationError`.

### Added

- `Squishling::RateLimitError`, a subclass of `LLMError` raised for an HTTP 429 once the adapter's own retries are used
  up, with `retry_after` (the provider's `Retry-After` in seconds, capped at an hour, or `nil`) so a background job can
  requeue itself. A `rescue LLMError` and `squish_fallback` still catch it. Both built-in adapters raise it; a custom
  adapter gets it through `http_failure(status, retry_after:)`. The OpenAI-compatible adapter's own backoff now honors an
  HTTP-date `Retry-After` too. Squishling never sleeps. `Squishling::Testing` scripts it with `fail(:rate_limit,
  retry_after: 30)` and `stub_squishling_error(klass, :rate_limit, retry_after:)`. See
  [Failures](docs/failures.md#rate-limits). (#147)
- `config.adapter` takes a list of candidates, such as `[{ type: :apple_fm }, :ruby_llm]`, and uses the first that is
  registered, has its gem, and answers `available?` (a new optional `Adapter::Base` hook, `true` by default). A custom
  adapter that raises `Adapter::MissingGemError` is skipped the same way, and the RubyLLM one now does. With no usable
  entry the first call, and `Squishling.verify`, raises a `ConfigurationError` naming each skipped candidate, never its
  options. See [Adapters](docs/adapters.md#choosing-from-candidates-and-squishling_adapter). (#148)
- `SQUISHLING_ADAPTER=<name>` replaces the default adapter ahead of `config.adapter`, so a developer or a deploy can pick
  another one without a code change. The name is a `config.adapters` entry or candidate, else the adapter you configured
  of that class (so `SQUISHLING_ADAPTER=openai_compatible` uses your `base_url`, not OpenAI's), else a registered adapter
  built with no options; two configured adapters of one class is a `ConfigurationError` asking you to name one. An
  escalation step's own `adapter:` and `Squishling::Testing` still win, an unknown name is a `ConfigurationError` that
  never repeats the value, and unset or blank changes nothing. `Squishling.verify` checks it. (#148, #167)
- An outer-loop agent can define an optional `report(output:, metadata:, error:)` and be sent the reports `squawk` gets:
  same keywords, same `squawk_on:` gate, the stopped call's final report once. It is the deliberate opt-in to output
  reaching an agent: `around` and an agent without `report` (the Coolhand one among them) still never see it, and
  `squawk: false` silences `report` too. See [Outer-loop agents](docs/outer-loop-agents.md#reports-and-output-report).
  (#145)
- `config.max_total_file_bytes` (100 MB), a cap on the bytes of all the files one call sends together, enforced before
  each read where the size is known so the file that would cross it is refused unread. See **Changed** and
  [Inputs](docs/inputs.md#limits). (#146)

### Changed

- **Behavior change:** after a `RateLimitError`, an escalation step's remaining same-model attempts are skipped and the
  next step is used; with no next step the error is raised (or handed to `squish_fallback`). A sample raises it at once,
  and a judge skips the same way. `squawk` reports `final: true` on the attempt that ends the call. Before, a 429 was a
  plain `LLMError` and was retried on the same model. A test that scripted `fail(:rate_limit)` and relied on that retry
  now moves to the next step: use `:server_error` for a retryable failure. (#147)
- **Behavior change:** a call that sends more than 100 MB of files in total now raises `InputRejectedError` before any
  request. That is above what any provider takes in one request, so such a call was already failing, after the bytes had
  been read and encoded. Set `config.max_total_file_bytes = nil` to restore the old behavior. `Image.from_path` now holds
  a file to `max_file_bytes` as well, checking its size before reading it. (#146)
- **Behavior change:** an `InputRejectedError` path quotes only a Symbol Hash key shaped like an identifier (a name you
  chose). Every String key is masked as `[key]`, including ones like `"jane_doe"` or `"MRN12345"` that are data, not
  schema. Sanitizers were never offered Hash keys, and that is now stated in [Inputs](docs/inputs.md). (#144)
- **Behavior change:** in a sample round (`:squishsum`, `:judged_squishsum`, a custom harness), every sample that was
  asked is now reported to `squawk` and the outer-loop agent before the first terminal error is raised, where before
  the later samples were paid for and never seen. A sample that could still retry reports `final: true` when another
  sample's last attempt or repeated reply ends the call, and the log no longer says "retrying" for it. The error the
  caller gets is the same, but a sibling's output is now checked after another sample has failed for good: an exception
  from `squish_validate`, a field's `validate:`, the `squawk` hook or an outer-loop agent raised there replaces the
  sample's error, so a `squish_fallback` that would have run before doesn't. (#153, thanks @yorzi, and #156)
- A `BudgetExhaustedError` raised before a sample round lists each completed round's distinct models in `models`, not
  only the first sample's. (#153, thanks @yorzi)
- A schema whose reference leads back to itself while still describing the same value (a `$ref` to itself, or through
  nothing but `allOf`, `anyOf`, `oneOf`, `not` or `if`) is now a `ConfigurationError` when the schema is built, and
  `Squishling.verify` reports it, instead of overflowing the validator's stack after a request was paid for. Recursion
  through `properties` or `items` is fine. To migrate, remove the self-reference. A schema first reached through a longer
  `$ref` chain now gets the checks an inline one gets, so `properties` without `type: "object"`, or a reserved property
  name, raises there too. Set `type: "object"` or rename the field. (#152, thanks @yorzi)
- An outer-loop agent that already has an unrelated method named `report` is now treated as this hook, and positional
  arguments raise `ConfigurationError` when it is assigned. Rename the method. (#145)
- `Data.define(:"a=")`'s `ArgumentError` while building a result class is now a `ConfigurationError`, so
  `Squishling.verify` collects it. Perplexity's `preset` is a reserved `params:` key. (#146)

### Fixed

- A result that was typed through a `$ref` chain longer than two hops, an escaped name, or an array index, or through a
  recursive schema, lost its fields and came back as a plain Hash (or raised). The builder now follows json_schemer's
  resolved references for as long as nothing typed it, and a result that was typed before is typed the same. (#152,
  thanks @yorzi)
- A result is produced only once `Run#samples` returns, so a custom harness that escalates after a sample failed can't
  have `accepted_request_id` name the dropped sample, and two agreeing boolean samples name the request of the sample
  that is returned. (#153, thanks @yorzi)
- An apprentice running on a non-inline runner now gets a copy of the call's inputs (Hashes, Arrays, Sets and Strings,
  all the way down), so a caller changing them after returning can't alter what `compare:`, `squish_validate`,
  `include_when:` or the report's `inputs:` see. Non-plain objects are still shared. (#146)
- `Squishling.verify` checks the `include_when:` keywords of an escalation step declared on a `squish_rescue`, which
  it skipped, so a mismatched one failed with an `ArgumentError` at runtime once the rescue fired. (#136, thanks @yorzi)

- A URL that `Image.from_url` refuses, or an OpenAI-compatible `base_url` the parser refuses, no longer stays on the
  error as its `cause`: the parser's message quotes the whole URL, query string and credentials included, and error
  trackers walk the cause chain.
- A judged harness no longer raises a bare `JSON::NestingError` when a candidate reply sits at JSON's own nesting limit
  (100) and the judge's wrapper around it goes past it.
- Concurrent sample requests are stopped, rather than left running unobserved, when a later request thread can't be
  created.

### Internal

- The Pages workflow is split into build and deploy jobs, so the deploy no longer races the artifact upload and a failed
  deploy can be retried alone. (#155)

### Thanks

- Thank you to @yorzi for #136 (`include_when:` checks for `squish_rescue` escalations), #152 (results typed through
  chained and recursive schema references) and #153 (every completed sample reaching `squawk`).

## [0.8.0] - 2026-11-28

Files and PDFs as plain inputs, a sanitizer over everything sent, a way to declare which Ruby errors the LLM recovers,
apprentice mode to measure a model against your Ruby, field-level validation rules, rejected-response feedback in
Coolhand, and caller-supplied call ids. Read **Changed** before upgrading: an argument that isn't plain data is now
refused rather than serialized, a `Pathname` argument now reads the file, the `:ruby_llm` adapter needs ruby_llm 2.2, the
default prompt-cache point moves to the end of the system prompt, the Coolhand outer-loop agent now sends feedback for
rejected responses, and observers are renamed to outer-loop agents.

### Added

- Files as plain inputs. Callers no longer wrap a file in `Squishling::Image`: a blob (Active Storage), upload, `File`,
  `StringIO`, `Pathname`, or binary String passed as an argument (or inside a Hash or Array, or as a `squish_context`
  value) is read as an image, a PDF (`Squishling::Document`), or text (HL7, FHIR, CSV). The JSON input carries
  `{"attached_image": N}` or `{"attached_document": N}` in its place, and the same file passed twice is attached once.
  `config.max_files` (20) and `config.max_file_bytes` (20 MB) cap what one call sends. Adapters declare what they take
  with `Adapter::Base#media_types(step)`: the RubyLLM adapter reads each model's modalities, and the OpenAI-compatible
  adapter sends PDFs as `file` parts, by default only to `api.openai.com`. A custom adapter that only defines `images?`
  keeps getting images. See [Inputs](docs/inputs.md). (#130)
- `squish_sanitize` (also `squish ... sanitize:` and `config.sanitizer`): a block offered every node of the input before
  any request, which returns what the model gets. Redact a value, convert a fax's TIFF or an iPhone's HEIC, or refuse
  with `reject.call`. The class, method, and config levels compose and none can be switched off; the Ruby path and
  `squish_fallback` still see the raw input. See [Inputs](docs/inputs.md). (#130)
- `Squishling::InputRejectedError`: raised before any request when a sanitizer rejects, a file is empty, unreadable, over
  `max_files`/`max_file_bytes`, or of a type no adapter sends. `rejections` lists each problem by input path, never a
  value, bytes, or a file name. It is not a `ConfigurationError`, and `squish_fallback` doesn't absorb it. (#130)
- `squish_rescue`: declares, once per class, which errors from the Ruby implementation the LLM recovers, in place of a
  hand-written `rescue ParseError => e; squish!(..., context: { error: e })` in every method. It takes the options of
  `squish!` plus `as:`, the context key of the error (`:error` by default). Only the Ruby path is rescued; a Squishling
  error is never rescued, and the first matching declaration wins. The error reaches the provider as its class and
  message, like any exception in context. `Squishling.verify` checks each declaration. See
  [Rescuing declared errors](docs/routing.md#rescuing-declared-errors-with-squish_rescue). (#126, thanks @agrberg)
- Apprentice mode: `apprentice_mode:` (class or method, with `when:`, `compare:`, and `report:`) returns the validated
  Ruby result to the caller and runs the LLM path on the same inputs alongside it, on every call or a sample, then
  compares the two typed results and hands them to a report hook and to outer-loop agents. A failure of the shadow run goes to
  the hook's `error:` and a log line, never to the caller. `config.apprentice_runner` (`:inline`, a `:thread` pool, or a
  callable) keeps the LLM off the caller's thread, and `config.apprentice_enabled = false` is a kill switch.
  `Squishling::Testing` gains `disable_apprentice!`/`without_apprentice`, `script.apprentice`,
  `requests_for(apprentice:)`, and `with_apprentice`. See [Apprentice mode](docs/apprentice.md). (#113)
- Every call has a `call_id` and every request a `request_id` (`"<call_id>.<n>"`), on `OuterLoopAgent::Call`, `squawk`
  metadata, and apprentice reports. With the `coolhand` gem the Coolhand outer-loop agent tags each log with it and sends the
  Ruby result as feedback on the accepted request; with coolhand 0.13 or later that feedback waits for its own log
  when it was queued in the same process. (#113)
- `Squishling.with_call_id("ticket-123") { ... }` gives the first squished call started in the block your id instead of
  a generated UUID, and `call_id:` on `squishling` and `squish` takes each call's id from an input or a Proc. The id is
  validated up front, goes to outer-loop agents, `squawk`, and reports, and never to the provider; `Squishling.verify` checks a
  declared one. See [Outer-loop agents](docs/outer-loop-agents.md). (#127)
- The block of `with_call_id` is yielded a `CallId::Handle` with `call_id` and `accepted_request_id`, the request that
  answered the call (`nil` for a Ruby-only call or a fallback). After a retry or an escalation that is `.2` or higher, so
  send feedback to it, not to `.1`. A block, lambda, or method that takes no argument keeps working. (#129)
- A class may define `to_squishling` to say what the model sees of it; see **Changed**. It is checked first, for any
  class but a `String` (a String subclass is sent as its text), `Image`, or `Document`: it shapes a `Struct`, `Data`, exception, or `Hash`/`Array` subclass too (so a field can be left out), and a
  presenter that also answers `download` is sent as what it returns instead of being guessed to be a file. An
  `OpenStruct` whose members are named `download` or `content_type` is sent as its members. See
  [Inputs](docs/inputs.md). (#128, #131)
- `Squishling::Image.from_url(url, media_type:)`: the media type of an image given by URL, which is otherwise read from
  the path's extension (`.png`, `.jpg`, `.jpeg`, `.gif`, `.webp`). A URL image with a known type is now checked against
  the adapter's `media_types` like any other file, so an adapter limited to `image/png` refuses a `.gif` URL. (#131)
- Field-level rules in `output_schema`: a top-level field can declare `validate: rule`, any callable taking the field's
  value and the method's inputs as keywords (`->(value, files:, **) { ... }`). It runs after the schema check and before
  `squish_validate`, and takes what `squish_validate` takes (`nil`/`true` to pass, `false`, a String, or an Array of
  Strings). Every failing field is re-asked in one message, each prefixed with the field's name, as
  `InvalidOutputError#error_details` entries with source `:validator`; an `optional` field the model left `null` is
  skipped. A rule that responds to `#description` has it appended to the field's `description:`, so the prompt and the
  check can't drift apart. `validate:` on a nested, unnamed, or non-callable field raises `ConfigurationError`, and
  `Squishling.verify` checks that each rule is callable and that a Proc's required keywords are inputs of the method.
  See [Rules for one field](docs/schemas.md#rules-for-one-field-validate). (#139)
- `cache: :system`: the prompt-cache point goes at the end of the system prompt, so per-call data is never written to the
  cache and a later call with different data still reads the stable prompt back. `cache: true` keeps the old
  whole-request point, and a Hash takes `scope: :system | :request` plus provider options (`ttl:`). `scope:` is
  Squishling's own key: `Adapter::Request#cache` carries it, the RubyLLM adapter strips it, and a custom adapter that
  reads `request.cache` reads `request.cache[:scope]` (the OpenAI-compatible adapter and the separate Apple FM and
  Claude Code adapters ignore `cache`, as before). See
  [Prompt caching](docs/configuration.md#prompt-caching). (#140)
- Outer-loop agents may define `invalid_output(rejection)`: it is told of every response that fails the output check (a parse
  error, the schema, a field `validate:` rule, or `squish_validate`) with an `OuterLoopAgent::Rejection` (`label`, `call_id`,
  `request_id`, `role`, `sample`, `attempt`, `attempts`, `model`, `errors`, `apprentice`): the failure messages, never
  the response, before the call retries, escalates, or raises. `Squishling::Testing` forwards it. See
  [Outer-loop agents](docs/outer-loop-agents.md). (#141)
- The Coolhand outer-loop agent uses it to send one `dislike` feedback per failure message on the request that produced the
  rejected response, so Coolhand shows what the model got wrong. It is sent from one bounded background worker (at most
  100 rejections wait; a burst or a slow Coolhand drops the rest, logged), so the call doesn't wait on it, and it needs
  a coolhand gem that tags logs with client ids (0.12+; from 0.13 the feedback also waits for its log).
  `config.coolhand_rejection_feedback = false` turns it off. See
  [Coolhand Labs](docs/coolhand.md). (#141)

### Changed

- **Breaking:** observers are now outer-loop agents, with no deprecated aliases (observers shipped in 0.7.0, so update
  these names when you upgrade). `config.observer` is `config.outer_loop_agent`; `Squishling::Observer` and its `Call`,
  `Usage` and `Rejection` are `Squishling::OuterLoopAgent` and `OuterLoopAgent::Call`, `Usage` and `Rejection`;
  `Squishling::Observers::Coolhand` is `Squishling::OuterLoopAgents::Coolhand`; and `Squishling::Testing::Observer` is
  `Squishling::Testing::OuterLoopAgent`. The values are unchanged (`nil` auto-detects Coolhand, `false` turns it off,
  `:coolhand`, or your own object), and so are the hooks an object defines (`around(call)`, `apprentice(review)`,
  `invalid_output(rejection)`) and the contract: it sees metadata, usage, and rejection messages, never the inputs,
  context, or output. `docs/observers.md` is now [`docs/outer-loop-agents.md`](docs/outer-loop-agents.md). (#143)
- **Behavior change:** with the Coolhand outer-loop agent active, a rejected response now sends `dislike` feedback to Coolhand
  (on by default; set `config.coolhand_rejection_feedback = false` to opt out). The messages can quote key names the
  model chose, or any value your own `squish_validate` or `validate:` messages interpolate, so keep those messages to
  the field and the constraint, never the value; an explanation is cut to 1,000 characters. (#141)
- A schema error that quotes a key the model chose now shows the JSON pointer to it on one line and cut to 100
  characters (whitespace, control and format characters, such as a newline or a bidi override, become a space), before
  it reaches the re-ask, `InvalidOutputError#message`, an outer-loop agent's `invalid_output`, or Coolhand. The rest of the
  message, the schema's own text such as an enum's values, is left whole, and a normal message is unchanged. Messages
  from your own `squish_validate` and `validate:` are never touched. (#131)
- **Behavior change:** with the RubyLLM adapter, a `params:` that sets `cache_control` now raises `ConfigurationError`
  when the call is made (before any request), pointing to `cache:`. Squishling's `cache:` decides where the cache point
  sits, and a `cache_control` param would put one on the whole request again, which is what the new `:system` default
  avoids. Use `cache: true`, or `cache: { scope: :request }` with its provider options. The OpenAI-compatible adapter
  doesn't act on `cache`, so it still passes a `cache_control` param on to the server, and `prompt_cache_key` and other
  routing hints are not affected by either adapter. (#131)
- **Behavior change:** the default prompt-cache point moves from the whole request to the end of the system prompt
  (`Configuration::DEFAULT_CACHE` is `{ scope: :system }`). With the RubyLLM adapter on Anthropic Claude, each call used
  to write "system prompt + this call's data", which a later call with different data never read; now it writes the
  stable prompt once and reads it back. If you relied on the whole-request point (a long conversation re-sent across
  retries, or a class called repeatedly with the same input), set `cache: true`. A bare `{ ttl: "1h" }` at any level is
  request scope and replaces the `:system` default, so write `{ scope: :system, ttl: "1h" }` to keep the system scope,
  which takes only `ttl:` as a provider option. `default_cache = nil` restores the new default. If a provider or model
  rejects cache controls (a 400, raised as `RequestRejectedError`), set `cache: false` for it: with the RubyLLM adapter
  that includes AWS Bedrock models other than Claude and Nova, which don't take a cache point. Whether a model takes
  one is for the adapter (RubyLLM) to know, and Squishling doesn't second-guess it. (#140)
- A `squish_validate` that returns more than 20 messages is now capped like a schema failure's: the first 20 are kept
  and a "... and N more errors" notice is added, the same as for field rules. (#139)
- **Breaking:** an argument or `squish_context` value that isn't plain data now raises `ConfigurationError`, naming its
  class and never its values, before any request. Plain data is `nil`, booleans, Strings, Symbols, numbers, `Time`,
  `Date`, `URI`, Hashes, Arrays, `Set`, `Struct`, `Data`, `OpenStruct`, exceptions, and files. Before, anything else went
  through `as_json`/`to_json`, so an ActiveRecord model sent every attribute. A custom `to_json` or `as_json` no longer
  controls what is sent (ActiveSupport defines both on every object): pass a Hash, or define `to_squishling` on the class
  to return what the model should see (cycle-guarded, and converted like any argument). `Testing.preview` and the scripted
  adapter apply the same check. See [Routing](docs/routing.md). (#128, #130)
- **Breaking:** the `:ruby_llm` adapter now needs `ruby_llm` 2.2 or newer (it was 2.1), because it passes an image URL's
  media type to `RubyLLM::Attachment`, whose `mime_type:` keyword arrived in 2.2. On 2.1 the adapter raises
  `ConfigurationError` when it is built; run `bundle update ruby_llm`. The OpenAI-compatible adapter needs no gem. (#131)
- **Behavior change:** with the RubyLLM adapter, an image given by URL that has no known media type (a path with no image
  extension, and no `media_type:`) now raises `ConfigurationError` before any request. RubyLLM used to download such a
  URL from your process to read its type, from any host it could reach, redirects followed, which made a user-chosen URL
  a server-side request forgery risk; the type is now passed to RubyLLM instead, so it doesn't. Pass
  `Image.from_url(url, media_type: "image/png")` or use a URL that ends in an image extension. RubyLLM can still
  download a URL image for a provider that can't fetch URLs itself (see
  [Adapters](docs/adapters.md#known-risk-the-rubyllm-adapter-downloads-some-image-urls-itself)); the OpenAI-compatible
  adapter never downloads. (#131)
- An input nested about 100 levels deep (JSON's own limit; the call's own arguments and context count toward it), or a sanitizer that keeps wrapping what it returns, raises
  `InputRejectedError` naming where it got too deep, instead of overflowing the stack (a `SystemStackError`, which isn't
  a `StandardError`). (#131)
- **Behavior change:** the RubyLLM adapter builds each chat in a RubyLLM context with `auto_upload_large_files` off. RubyLLM's default sends an
  attachment over a provider's size threshold to that provider's Files API, which isn't what a squished call's files
  are for; they go with the request, bounded by `max_file_bytes`. The global RubyLLM configuration is not changed.
  (#131)
- **Behavior change:** a `Pathname` argument used to go out as text and now reads the file. The default `max_files` and
  `max_file_bytes` limits also apply to an explicit `Squishling::Image`, and a Hash's keys reach a sanitizer as Strings.
  (#130)
- `Squishling.with_call_id`'s block is yielded a `CallId::Handle`; code whose block takes no argument works unchanged.
  (#129)

### Fixed

- A `:squishsum` or `:judged_squishsum` call whose output schema isn't an object (a String enum, an Array) raised
  `NoMethodError` or `TypeError` when the two samples disagreed, instead of `DisagreementError`, so `squawk` never got
  its stop report and `squish_fallback` never ran; a judge crashed the same way before it could be asked. Both now work
  on the bare JSON values: `DisagreementError#candidates` and `#raw` hold them as they are (a typed result still shows
  as its `to_h` with symbol keys in `#raw`), and the judge is sent them. `Squishling::Testing.stub_error(...,
  :disagreement)` accepts them too. (#135, thanks @yorzi)

- `squishsum`/`judged_squishsum` with a boolean or nullable output schema no longer raise `NoMethodError` when a sample
  returns `false` or `nil`: a valid falsy result was mistaken for one still to be asked. In the same family,
  `result(false)` and `result(nil)` now build a result (they built `{}`, which failed validation), and
  `Testing.stub_result` takes a bare value, so a boolean or nullable result can be stubbed. On an object schema,
  `result(nil)` and `result(false)` now say "value at root is not an object" where they said "missing required
  properties", and `stub_result(klass, nil, name: "x")` (a value and keywords) raises `ArgumentError`. (#131)
- A method's `sanitize:` is no longer dropped when a subclass, or the same class, declares the method again with
  `squish`: the declarations' sanitizers add up, parent first. (#131)
- An apprentice run whose LLM result is `nil` (a nullable schema) now reports its request id and model, so the Coolhand
  feedback is sent for it too; two agreeing `false`/`nil`/`true` samples name the first sample's request as the
  accepted one; and, with the `:thread` apprentice runner, the last run's Coolhand feedback is sent when the process
  exits. (#131)

### Internal

- Development dependencies: `ruby_llm` 2.2.3, `coolhand` 0.13, RuboCop 1.92.3, and WebMock 3.36.0; `ruby/setup-ruby` 1.343.0 in CI;
  `rubygems/release-gem` 1.4.2 in the Publish workflow, which fixes the `await-release` step that turned the v0.7.0
  Publish run red after the gem was pushed. (#112, #114, #115, #117, #118)

### Thanks

- Welcome and thank you to @agrberg, whose first contribution to Squishling, #126, adds `squish_rescue`.
- Welcome and thank you to @yorzi, whose first contribution to Squishling, #135, fixes a crash when samples disagree
  on an output schema that isn't an object.

## [0.7.0] - 2026-11-23

Images as call inputs, mixing adapters in one escalation, and structured Ruby values that now reach the model as
structure. Read **Changed** before upgrading: a `Struct`, `Data`, `OpenStruct`, or `Set` argument is sent differently.

### Added

- `Squishling::Image`: a squished method can read images. Build one from bytes (`Image.new(data:)`, the media type read
  from the bytes), a file (`Image.from_path`), or a URL the provider fetches (`Image.from_url`), with an optional
  `detail: :low | :high`, and pass it as an argument, inside a Hash or Array, or as a `squish_context` value. The JSON
  input carries `{"attached_image": N}` in its place and the images go with each chat's first message, after the text;
  the Ruby path gets the `Image` unchanged. A retry continues the chat, an escalation starts a fresh chat that carries
  them again, samples and a `:chat` judge are sent them, and a `type: :judgment` judge can't see them, so that
  combination raises `ConfigurationError`. PNG, JPEG, GIF, and WebP are supported. An image's `inspect`, `to_s`,
  `as_json`, `to_json`, and YAML describe it (media type and size, or a URL without its query), and `Marshal` refuses
  it, so its bytes don't reach logs, errors, or `squawk`. Known risk: with the RubyLLM adapter, RubyLLM may download an
  image's URL from your process, from any host it can reach, so only build an `Image` from a URL or path you trust: see
  [Images](docs/images.md#untrusted-urls-and-paths). (#110)
- `Adapter::Base#images?` (default `false`): an adapter that takes images sets it, and then receives a chat's first
  message as content parts (`{ type: :text, ... }`, then `{ type: :image, image: Squishling::Image }`). A call with
  images through an adapter without it, on any of its steps, raises `ConfigurationError` before the first request, so
  existing custom adapters keep getting String content. The RubyLLM and OpenAI-compatible adapters take images, and
  `Testing::Request#images` and `squishling_preview`'s `images:` show what was sent. See [Images](docs/images.md). (#110)
- `config.adapters`, a Hash of named adapters (each value takes anything `config.adapter` does, and is built when
  assigned), and an `adapter:` key on escalation steps, so one escalation can run, say, Apple FM, Claude Code, and Ollama
  in sequence. A step without `adapter:` keeps using `config.adapter`. `adapter:` also works on `squish!`'s
  `escalation:`, on `default_escalation`, and on a harness's `judge:` step. An unknown adapter name raises
  `ConfigurationError` before the call's first request (judge steps and custom-harness stages included), and
  `Squishling.verify` reports it ahead of time. Error semantics are unchanged: an `LLMError` moves to the next step; a
  `ConfigurationError` still ends the call. See [Mixing adapters](docs/adapters.md#mixing-adapters-in-one-escalation).
  (#100)
- `Adapter::Request#adapter`, `Observer::Call#adapter`, and `Testing::Request#adapter` carry the step's adapter name
  (`nil` for the default adapter). In tests, `step(adapter: :name)` selects a reply by it, and `Squishling::Testing`
  routes every name in `config.adapters` to its scripted adapter. (#100)

### Changed

- **Behavior change:** a `Struct`, `Data`, or `OpenStruct` argument or `squish_context` value now reaches the model as an
  object of its members (its `to_h`), and a `Set` as an array, instead of Ruby's `inspect` text such as
  `#<struct S a="secret">`. A model that was reading `#<struct S a="x">` now receives `{"a": "x"}`, and the class name is
  no longer sent. All members are sent, so pass a Hash or define `to_h` to leave a field out. A value that contains
  itself, or whose `to_h` doesn't return a Hash, raises `ConfigurationError`. `assert_sent_arguments` compares against what was actually sent. See
  [Routing](docs/routing.md). (#95, #106)
- `Squishling.verify` checks the default adapter only for the steps that use it when `config.adapters` is set, and checks
  every `adapter:` a step or judge names. (#100)

### Internal

- Development dependencies: `ruby_llm` 2.2, `coolhand` 0.11, RuboCop 1.92.2, and `ostruct` (no longer a default gem on
  Ruby 4.0); `ruby/setup-ruby` 1.338.0 in CI. (#103, #107, #108, #109, #106)
- The `prep-release` and `finish-release` skills credit outside and first-time contributors. (#105)

## [0.6.0] - 2026-11-01

Prompt caching, on by default. Read **Changed** before upgrading: requests now ask the provider to cache the stable
prompt, which can bill a cache write on providers that charge for one.

### Added

- Prompt caching: a `cache` setting that asks the provider to cache the stable prompt (the purpose and the input note in
  the system prompt), so a repeated call can read it back instead of paying for it again. It is `true`, `false`, or a
  Hash of options such as `{ ttl: "1h" }`, set with `config.default_cache`, `squishling cache:`, `squish :method,
  cache:`, `squish!(cache:)`, or an escalation step's `cache:`; the more specific level wins. There is no class-level
  `cache false` macro, since it would collide with `ActiveRecord::Base.cache`: use `squishling cache: false`. The RubyLLM
  adapter asks for it with `Chat#with_caching` and sends no cache controls when it is off; a System One judgment is never
  cached. See [Prompt caching](docs/configuration.md#prompt-caching). (#79, #80)
- `Observer::Usage` gains `cache_read_tokens` and `cache_write_tokens`, and `Adapter::Request`, `ModelPath::Step`, and
  `Testing::Request` gain a `cache` member (defaulting to `false`, so existing constructors keep working). Adapters that
  report cache usage put `:cache_read_tokens` and `:cache_write_tokens` in `Adapter::Response#tokens`. (#79, #80)
- `config.budget_counts_cache_reads` (default `false`, `true` or `false` only): whether the tokens a request reads from the
  provider's prompt cache count toward `max_total_input_tokens`. (#97)

### Changed

- **Behavior change:** prompt caching is on by default (`config.default_cache` is `true`). With the RubyLLM adapter, a
  provider that bills for cache writes (such as Anthropic Claude) may charge a write premium on the first call. Set
  `config.default_cache = false`, or `cache: false` on a class, method, or step, to opt out. A model that can't take
  cache controls may reject the request, which raises `ConfigurationError`: set `cache: false` for that model. The
  OpenAI-compatible adapter ignores the setting. (#79, #80)
- **Behavior change:** `max_total_input_tokens` now counts the tokens written to the prompt cache, which RubyLLM
  reports apart from `input_tokens`, so a call that writes a large cached prompt can reach the budget sooner than before.
  Tokens read from the cache are left out unless `budget_counts_cache_reads` is `true`. Output tokens are unchanged.
  (#79, #80, #97)
- **Behavior change:** the OpenAI-compatible adapter reports `input_tokens` net of cached tokens, as every adapter
  does (the cached reads go to `cache_read_tokens`, and a server's cache writes to `cache_write_tokens`). A custom
  adapter's `input_tokens` should likewise exclude cached tokens. Code that read `input_tokens` from `squawk` usage or an
  observer for this adapter will see a smaller number on cache hits. (#79, #80)

### Documented

- The adapter docs list the separate [`squishling-apple_fm`](https://github.com/Coolhand-Labs/squishling-apple-fm-adapter)
  and [`squishling-claude_code`](https://github.com/Coolhand-Labs/squishling-claude-code-adapter) adapter gems. (#94)

## [0.5.1] - 2026-10-31

The v0.5.0 red-team follow-ups (#70): data-egress, secret-leakage, and misclassification fixes. Several of them change
behavior that used to work, so read **Changed** before upgrading.

### Added

- The OpenAI-compatible adapter takes `allow_insecure_http:` (default `false`), `max_response_bytes:` (default 8 MiB), and
  `total_timeout:` (default `open_timeout + 2 * read_timeout`, per attempt). See **Changed** for what they guard.
  (#74, #86)
- `keep_cause: true` on the RubyLLM adapter keeps the provider's original exception as `cause`. (#76, #84)
- `Adapter::Base#http_failure(request, status:, body:, via:)`, an overridable `context_length?(status:, body:)` hook, and
  `sanitized_cause(error, status:)` for custom adapters: one shared mapping from an HTTP status to `LLMError`,
  `ConfigurationError`, or `RequestRejectedError`, and a body-free `cause`. See [Adapters](docs/adapters.md). (#72, #76,
  #84, #88)
- `squawk` metadata gains `stopped:` (`:budget`, `:disagreement`, or `nil` for an ordinary attempt). (#73, #87)

### Changed

- **Behavior change:** a `NotImplementedError` raised by code a squished method calls (an abstract method on another
  object, a helper, a block) now propagates instead of sending the method's arguments to the provider. Only the
  method's own stub routes to the LLM: `def x = raise NotImplementedError`, `define_method`, a prepended module, and an
  undefined method. To use the LLM from a rescue deeper in the stack, call `squish!` in the method. (#71, #83)
- **Behavior change:** `error.cause` from the RubyLLM adapter is now an `Adapter::ProviderFailure` that names only the
  original's class and HTTP status (`RubyLLM::RateLimitError, HTTP 429`) and keeps its backtrace, because the original's
  message is the provider's response body, which can echo request content and which error trackers such as Sentry report
  from the cause chain. This reverses 0.4.0's choice to keep the original: code that read `e.cause.message` or
  `e.cause.is_a?(RubyLLM::...)` needs `keep_cause: true`. The OpenAI-compatible adapter's transport causes carry no body
  and are unchanged. (#76, #84)
- **Behavior change:** a provider failure is classified by the adapter from its HTTP status and structured error
  `code`/`type`, no longer from the provider's message text. Both adapters now agree: 408, 413, 429, and 5xx are
  `LLMError`; 401, 402, 403, 404, and 3xx are `ConfigurationError`; every other 4xx is a `RequestRejectedError`. On
  RubyLLM, 402, 404, and 422 were retryable `LLMError`s. A context overflow is an `LLMError` (so it retries and
  escalates) only when the body's `code`/`type` is `context_length_exceeded`, the adapter recognizes it (the
  OpenAI-compatible adapter still matches the usual wordings, no longer a bare "maximum ... tokens"), or RubyLLM raised
  its `ContextLengthExceededError`; one that is only in the message text now raises `RequestRejectedError`. (#72, #88)
- **Behavior change:** the OpenAI-compatible adapter refuses to send an `api_key` or `Authorization` header over
  `http://` to a host that isn't loopback (`localhost`, `*.localhost`, `127.0.0.0/8`, `::1`), raising
  `ConfigurationError`. A LAN or Docker setup such as `http://ollama:11434/v1` needs `allow_insecure_http: true`.
  Successful responses over `max_response_bytes` raise `LLMError`, requests send `Accept-Encoding: identity` and a
  compressed successful reply is refused, and `total_timeout:` bounds a whole attempt, not each read. None of those is
  retried by the adapter. A failure status (4xx, 5xx, redirect) is classified by its status even when its body is
  compressed or over the cap. (#74, #86)
- **Behavior change:** a hand-written Hash `output_schema` with `properties` but no `type: "object"`, at the root or
  nested (a property, array `items`, an `optional` branch, a `$ref` target), now raises `ConfigurationError` when the
  schema is built, and `Squishling.verify` reports it. Add `type: "object"` (or a union that includes it). Schematist
  schemas are unaffected. (#77, #81)
- **Behavior change:** a schema with a remote or unresolvable `$ref` now raises `ConfigurationError` when it is built
  (and in `verify`), not a raw `JSONSchemer::UnknownRef` on the first reply. A Hash or Array argument that contains
  itself raises `ConfigurationError`, not `SystemStackError`. `cached_content` joins the reserved `params` keys. (#78,
  #85)
- **Behavior change:** the `squawk` hook now also runs once when a call ends on `BudgetExhaustedError` or
  `DisagreementError`, with `output: nil`, `final: true`, and `stopped:` set, so `squawk_on: :final` and `:rejections`
  see those endings. A hook that assumes every call has output or usage should skip calls where `metadata[:stopped]` is
  set. (#73, #87)
- `Marshal.dump` of an `OpenAICompatible` adapter (or a config holding one) now raises `TypeError`, and its API key and
  header values show as `[REDACTED]` in `to_yaml` and `as_json`, as they already did in `inspect`. Rebuild the adapter
  from its options instead of caching a dump. (#75, #82)

### Fixed

- A provider 400 whose error `message`, `code`, or `type` is not valid UTF-8 (for example an echo cut mid-character) now
  raises `RequestRejectedError` like any other 400, instead of a bare `ArgumentError` that is not a Squishling error.
- A `ConfigurationError` for a rejected `config.adapter`, `observer`, or `squawk` now names the object's class instead of
  its `inspect` output, which could print an instance variable such as an access token.
- `Schema::CACHE` holds its keys weakly, so schema classes replaced by a Rails code reload can be collected. Two equal
  Hash schemas now share one cached `Schema`. (#78, #85)

### Documented

- `Observer::Call#purpose` is the fully rendered system prompt, including `append_to_purpose` source and procs: treat it
  as sensitive. `Testing::Stubs` hooks persist after `Testing.reset!`; `Testing.no_llm_call` swaps the process-wide
  adapter, so it is not safe under parallel test threads; `Run#produced?` compares by identity. (#78, #85)

## [0.5.0] - 2026-10-28

### Added

- Pluggable adapters: provider requests go through an adapter (`Squishling::Adapter::Base`, a stateless
  `complete(request)`), set with `config.adapter` or registered with `Squishling.register_adapter`. Two ship:
  `:ruby_llm` (the previous behavior) and `:openai_compatible`, plain `Net::HTTP` against any `/chat/completions`
  endpoint with retries and strict `json_schema` output, which keeps keys and provider text out of errors, logs, and
  `inspect`. See [Adapters](docs/adapters.md). (#47)
- `include_when:` on an escalation step: a Proc called like `squish_when` (the method's inputs as keywords, on the
  instance) that leaves the step out of a call when falsy, for example a model without a BAA. Steps are filtered before
  rotation, and a call left with no steps raises `ConfigurationError`. (#46)
- `squishling/testing` (opt-in, `require "squishling/testing"`): a scripted adapter that records requests and
  conversations, `assert_no_llm_call`/`forbid_provider_calls!`, schema-validated `stub_result`/`stub_error`,
  `validate`/`fallback_for`/`preview`, schema-driven `valid_reply_for`/`invalid_reply_for`, squawk capture, and
  Minitest and RSpec mixins. See [Testing](docs/testing.md). (#44, #50)
- `Squishling.verify`/`verify!` check every squished class without a request (output schema and typed result, resolved
  escalation, params and squawk, harness and judge, the keywords `include_when:`/`squish_when` take, and the adapter),
  reporting every problem; `verify!` raises `VerificationError`. Squished classes are tracked in a weak registry
  (`Squishling.squished_classes`). A `squishling:verify` rake task (with a Rails Railtie) and a `be_squishling_valid`
  RSpec matcher (`require "squishling/rspec"`) wrap it. See [Verifying squished classes](docs/verifying.md). (#48, #67)
- Per-call token budgets: `max_total_output_tokens:` and `max_total_input_tokens:` (on `squishling`, `squish`,
  `squish!`, and `default_max_total_*` in `Squishling.configure`; layered limit by limit, `false` lifts one) cap what one
  call spends across its escalation attempts, squishsum sample rounds, and judge. A request in flight is never cut short,
  so a call can end above the limit by one request. Once a limit is reached the call raises `BudgetExhaustedError`, an
  `InvalidOutputError`, so `squish_fallback` still receives it. (#55, #68)
- `squawk_on:` (`:all`, `:rejections`, `:retries`, `:final`, or a list) filters which attempts reach the `squawk` hook,
  settable with `config.squawk_on`, `squishling squawk_on:`, and `squish :method, squawk_on:`. The default `:all` keeps
  the old behavior. (#58, #69)
- `Adapter::Response#finish_reason` (a Symbol such as `:stop` or `:max_tokens`), filled by both built-in adapters.
  `InvalidOutputError` gains `finish_reason` and `truncated?`, with a fixed note in its message and log line when the
  reply was cut off, and `squawk` metadata gains `finish_reason`. (#54, #60)
- `InvalidOutputError#error_details`: `InvalidOutputError::Detail` entries (`message`, `source` of `:schema`,
  `:validator`, `:parse` or `:squishling`) with a `model_derived?` predicate that is true only for schema errors, which
  can name a key the model chose. Escape just those when forwarding messages to a chat webhook, HTML, or markdown.
  `#errors` is still an Array of Strings (now frozen). (#57, #62)
- `RequestRejectedError` (a `ConfigurationError`) for a provider's 400, with `provider_status` and `provider_code` read
  as plain tokens from the error body (`INVALID_ARGUMENT`, `invalid_request_error`). The provider's message is still
  never repeated. (#52, #53)
- `retry_temperature:` on an escalation step sets the temperature for same-chat retries only. (#56, #61)

### Changed

- **Breaking change:** `ruby_llm` is no longer a runtime dependency of the gem. Apps that use the RubyLLM adapter (the
  default when no adapter is configured and `ruby_llm` is loadable) must now list `gem "ruby_llm"` in their own
  Gemfile, and `require "ruby_llm"` before `RubyLLM.configure` if they don't use `Bundler.require`; or switch to
  `config.adapter = :openai_compatible`. (#47)
- **Behavior change:** a schema property named like a method the typed result needs (`class`, `hash`, `to_h`,
  `members`, `inspect`, `is_a?`, ...) now raises `ConfigurationError` when the schema is built, before any request,
  instead of replacing that method on the result class and failing late. Rename such fields (`class` to
  `ticket_class`); the reserved names are listed in [Output schemas](docs/schemas.md). (#43, #49)
- **Behavior change:** when a same-chat retry returns the exact reply it was just rejected for, Squishling skips the
  step's remaining attempts and moves to the next step (or raises `InvalidOutputError` right away on the last step);
  samples end early the same way. `InvalidOutputError#attempts` counts requests actually made, `squawk` metadata gains
  `repeated:`, and `final:` now means no attempt follows a rejection. Size a step's `attempts:` for replies that can
  differ. (#56, #61)
- A provider 400's "Check params" hint now names a param only when the provider's error body names one you configured,
  and otherwise says the params, output schema, or input may be invalid. An array-wrapped overlong-context 400 from the
  OpenAI-compatible adapter is now an `LLMError`. (#53)

### Fixed

- A raw Hash `output_schema` that omits `type: "object"` no longer lets a non-object reply (a String, Array, or number)
  reach the typed result as a `NoMethodError`; it is now invalid output, retried, escalated, and sent to
  `squish_fallback` like any other. Schemas built with Schematist always had `type: "object"`.
- `RequestRejectedError`'s `provider_status` and `provider_code` no longer accept a hyphenated token, so a key-shaped
  string a gateway echoes into an error body is never repeated in our message. The RubyLLM adapter's "invalid params"
  `ConfigurationError` now names the param keys, not their values.

### Internal

- Development dependencies: `ruby_llm` 2.1.1, `coolhand` 0.10.0, and `rubocop` 1.92.1; CI pins `ruby/setup-ruby` v1.335.0
  so the matrix resolves Ruby 3.3.13, 3.4.12, and 4.0.9. A `finish-release` skill now tags and publishes a reviewed
  release-prep PR. (#45, #51, #59, #63, #64, #65)

## [0.4.0] - 2026-10-18

### Added

- Custom harnesses: `Squishling.register_harness` (with `Squishling.harnesses` and `reset_harnesses!`) and
  `Squishling::Harness::Base` let you write your own harness and use it anywhere a built-in works (`harness:`,
  `squish!`, `default_harness`). A harness gets a `Squishling::Run` with `escalate`, `samples`, `judge`, `agree?`,
  `stage`, and `log`, so it keeps model, provider, and params resolution, `squish_validate`, concurrent samples, and the
  normal failure handling; it can only return typed results its `Run` produced, and its options are validated when it
  is declared. The built-in `:escalation`, `:squishsum`, and `:judged_squishsum` now run on the same interface.
  `squawk` metadata gains `role:` and `sample:`. See [Custom harnesses](docs/harnesses.md#custom-harnesses). (#31)
- Round-robin models: escalation steps that share a `priority:` form a tier. Each call rotates which model in the tier
  goes first (counted per class and method, shared across threads), and the tier's other models are tried before the
  next priority. `rotate: false` on a step pins its tier to the order written. (#38)
- `config.observer`: an around-style hook (`around(call) { ... }`) wrapped around every provider request, on the thread
  that makes it, so a `:squishsum` sample's observer runs on its worker thread. It is told the request's `Observer::Call`
  and gets back only an `Observer::Usage` (token counts and model), never the response. An observer that yields twice
  or never raises `ConfigurationError`, and one that rescues the request's error has it raised again. See
  [Observers](docs/outer-loop-agents.md). (#25, #40)
- A bundled Coolhand observer (`observer = :coolhand`) that declares each call's workload (`Class#method`) and template
  (`squish:L<n>`, `sample:a`, or `judge`) through `Coolhand.with_context`. The workload's description is
  `Class#method`, or `Class#method (rescue)` when a `squish!` call handed the call to the LLM (`Observer::Call#handed_off`),
  never the purpose text. It needs coolhand 0.9.0 or newer. See
  [Coolhand Labs](docs/coolhand.md). (#40)
- A docs page and landing-page section on the architecture, an explainer site in `site/` deployed to GitHub Pages, and
  per-field `description:` documented as the best practice over `purpose` guidance. (#30, #33, #34, #36)

### Changed

- **Behavior change:** when the `coolhand` gem is loaded and configured (an API key, not disabled), Squishling now
  declares each request's workload and template to it automatically. Nothing changes for apps without Coolhand. To
  opt out, set `config.observer = false`.
- **Behavior change:** two escalation steps may now share a `priority:` (they used to raise `duplicate order:`), and
  they rotate per call as described above. If you relied on a fixed order between tied steps, give them distinct
  priorities or set `rotate: false`.
- `order:` on an escalation step is deprecated in favor of `priority:`. It still works, with a deprecation warning, and
  giving both on one step raises `ConfigurationError`. Judge and harness steps take no `priority:` or `rotate:`. (#38)
- **Behavior change:** `LLMError` and the `ConfigurationError` for a rejected request (400), bad credentials, or a
  forbidden key no longer repeat the provider's own message, which can echo request content or part of an API key into
  logs and error trackers. They carry the error class and HTTP status (`RubyLLM::RateLimitError, HTTP 429`); the
  provider's message is still on `cause`. If you matched on provider text in `e.message`, read `e.cause.message`
  instead.
- `docs/measuring-tokens.md` now points to observers for bringing your own metrics instead of walking through a
  hand-rolled one. (#40)

### Removed

- **Breaking change:** the `:ensemble` and `:judged_ensemble` harnesses added in 0.3.0 are gone. `harness: :ensemble`
  or `:judged_ensemble` (and `default_harness`) now raise `ConfigurationError` (unknown harness). Use `:squishsum` or
  `:judged_squishsum`, which sample the first escalation step twice with the judge defaulting to the next step, or
  write a custom harness. (#22, #24)

### Internal

- CI gains an exhale duplication and complexity gate (`bin/exhale`), and dependabot bumps `rubocop` (1.92), `ruby/setup-ruby`,
  and `actions/upload-artifact`. These are development-only changes. (#27, #28, #29, #41)

## [0.3.0] - 2026-10-10

### Added

- Harnesses: a `harness:` option (on `squishling`, `squish`, `squish!`, and `default_harness` in
  `Squishling.configure`) chooses how a call uses its escalation. `:escalation` is the existing behavior and stays
  the default. `:squishsum` asks the first escalation step twice, concurrently, and accepts the result only when the
  two samples agree (exact match, or a custom `compare:`). `:judged_squishsum` sends a disagreement to a judge: the
  next escalation step or a dedicated `judge:` step, either a chat model or a Jev-style decision model through
  `RubyLLM.judge`, with a default prompt you can override through `judge_instructions:`. Samples that still disagree
  raise the new `Squishling::DisagreementError < InvalidOutputError`, which carries both typed results, and
  `squish_fallback` remains the only fallback. See [Harnesses](docs/harnesses.md). (#16)
- `:ensemble` and `:judged_ensemble` harnesses: like the squishsum ones, but the two concurrent samples come from the
  escalation's first and second steps (a cross-model check) instead of the first step twice, each retrying within its
  own step's `attempts:`. A judged ensemble's judge defaults to the third step, or `judge:`, and
  `DisagreementError#models` names the model behind each sample. An ensemble needs at least two distinct steps (adjacent
  identical steps count as one step's attempts) or it raises `ConfigurationError` before any request. (#20)
- `squawk`, an opt-in hook for sending what the model returned to an error tracker or tracing tool. It is called after
  every LLM attempt (every sample and judge attempt under a harness) with `output:`, `metadata:`, and `error:`, and
  can be set on `Squishling.configure`, `squishling`, and `squish`. It does nothing by default, and exceptions it
  raises propagate unchanged. (#15)
- `forward_rejected:` on escalation steps. When an attempt is rejected and the next step starts, the previous
  output is forwarded to that step's provider by default (unchanged behavior); set `forward_rejected: false` to start
  that step from the original input alone. (#14)
- `include Squishling` raises `ConfigurationError` when the class inherits a method Squishling would override (for
  example `Sinatra::Base.call`) instead of silently shadowing it. See [Naming and collisions](docs/naming.md). (#17)

### Documentation

- A new guide, [Measuring token spend](docs/measuring-tokens.md), covers working out what each squished path costs
  (with Coolhand Labs, the `squawk` hook, OpenTelemetry, LangSmith, or RubyLLM's instrumenter), and the README is
  reworked around using Squishling to harden code paths as the economics justify it. (#21)

### Changed

- **Breaking:** the DSL method `instructions` is now `purpose`, and `append_instructions` is now `append_to_purpose`,
  including the `instructions:`/`append_instructions:` keywords on `squishling`, `squish`, and `squish!`. There are no
  aliases. Rename them in your classes: `instructions "..."` becomes `purpose "..."`, and
  `append_instructions: [...]` becomes `append_to_purpose: [...]`. The error for a missing prompt now says
  "has no purpose". (#17)
- **Breaking:** `ruby_llm` must now be `~> 2.1` (was `~> 2.0`); run `bundle update ruby_llm`. (#16)
- **Breaking:** every value a method with an `output_schema` returns is now validated and typed, not only Hashes. On
  the Ruby path and in `squish_fallback`, a `nil`, String, Array, or other non-Hash return that used to pass through
  now raises `InvalidOutputError`; return a Hash (or `result(...)`) that matches the schema. A result of the schema's
  own class passes through, another schema's result is re-validated, and values JSON can't represent (`NaN`,
  `Infinity`, cycles) raise `InvalidOutputError` instead of a raw JSON error. Inner calls (`super`, or the method
  called from `squish_when` or a fallback) still only type Hashes, so overrides can reshape values. (#13)
- **Behavior change:** a provider now travels with the model declared at the same level on a class too. A subclass
  that declares its own `model:` or `escalation:` no longer inherits its parent's `provider:`, which could send the
  whole payload to the parent's provider under another provider's model name. If you relied on that, set `provider:`
  next to the subclass's model.
- **Behavior change:** a `provider:` with no model beside it now raises `ConfigurationError` instead of being
  silently ignored (the default provider was used). `squish ..., provider: ...` needs a `model:` or `escalation:` in
  the same call, as `squish!` already did; `squishling provider: ...` needs one in the call or already declared on that
  class. Move the `provider:` next to a model, or use `config.default_provider` with the default model.
- The `result` alias for `squishling_result` is no longer added when the class already has a `result` (its own or
  inherited); use `squishling_result` there. (#17)
- `InvalidOutputError#message` and `config.logger` warnings no longer quote the model's response. For unparseable JSON
  they report only the line and column; the raw output stays in `InvalidOutputError#raw`. (#15)

### Fixed

- A number a model writes outside the range JSON can represent (such as `1e400`, which parses to `Infinity`), or a
  string with invalid UTF-8, was accepted as valid, while the same value from a Ruby method was rejected. It is now
  invalid output on the LLM path too, and no longer raises a bare `JSON::GeneratorError` when `:squishsum` compares samples.

### Security

- Params can no longer replace the strict output format or tools through the containers that also hold ordinary
  settings: `generationConfig`/`generation_config` (Google Gemini) and `completion_args` (Mistral Conversations) now
  reject their format and tool keys, with symbol or string keys, and a non-Hash value for them is rejected.
  `tool_config` is reserved at the top level. Settings such as `topK` still work. (#12)
- The previous model's rejected output forwarded to the next escalation step is capped at 4,000 characters
  (`Invoker::MAX_FORWARDED_CHARS`), with a truncation marker. (#14)
- Model output is kept out of error messages and logs (see the `InvalidOutputError#message` change above); `squawk`
  is the one sanctioned way for it to leave the process. (#15) A chat judge's `reason` is model-written, so
  `DisagreementError#message` and the logs no longer include it; read it from `DisagreementError#reason`. A
  `:judgment` judge's message still carries the choice and probability, and a choice other than `a`, `b`, or `neither`
  is no longer repeated.
- Only the first 20 validation errors (plus a count of the rest) are fed back to the model, logged, and put in
  `InvalidOutputError#message` for one invalid output, so a very large malformed response can no longer produce a
  megabyte-sized retry message or log line.

## [0.2.0] - 2026-10-09

### Added

- Model escalation: `escalation:` (and `default_escalation` in `Squishling.configure`) declares an ordered list of
  steps, each a model name or a Hash with `model:`, `attempts:`, an optional explicit `order:`, `provider:`, and
  `params:`. Invalid output or an `LLMError` moves on to the next attempt. Attempts on the same step continue one
  conversation; a new step starts a fresh chat that is told about the rejected output and its errors.
  `ConfigurationError` never escalates. Works per method, per class, in config, and per `squish!` call; the first
  level that declares a model or escalation wins and levels are never merged. `InvalidOutputError#models` lists the
  model tried on each attempt. (#6)
- `squish_validate` (and `validate:` on `squish`): Ruby checks on schema-valid LLM output. Return `nil` or `true` to
  accept, or `false`, a String, an Array of Strings, or a dry-validation style result to reject the output and
  trigger the next attempt. Deterministic and fallback returns are not run through it. (#6)
- Conditional schema rules: Schematist's `given` and `dependent` (JSON Schema `if`/`then`/`else`,
  `dependentRequired`, and `dependentSchemas`) are kept out of the schema sent to the provider, whose strict mode
  doesn't support them, and are still enforced locally on every result. (#6)

### Changed

- **Breaking:** `config.max_retries` is removed; reading or setting it raises `ConfigurationError` with a migration
  hint. The escalation now decides how many attempts run, and a plain `model:` makes a single attempt. To keep the
  old behavior (two attempts on one model), set
  `config.default_escalation = [{ model: "your-model", attempts: 2 }]`. (#6)
- `squish!`'s Ruby-to-LLM handoff is now described as "handing off", so "escalation" only means the model list.
  `squish!` also accepts `escalation:` (instead of `model:`) for one call. (#6)

### Fixed

- A method with an unnamed positional parameter (a destructuring parameter such as `def call((a, b), second)`) sent
  every later argument to the LLM under the wrong name. Each argument now keeps its own name, and unnamed ones are
  sent as `arg0`, `arg1`, and so on.

### Security

- Params can no longer override the system prompt, tool config, or structured-output format through the camelCase
  and plural request keys used by Google Gemini, Amazon Bedrock Converse, and Mistral Conversations
  (`systemInstruction`, `cachedContent`, `toolConfig`, `outputConfig`, `inputs`); these now raise
  `ConfigurationError` like the other reserved keys.

## [0.1.0] - 2026-10-08

Initial release.

### Added

- `include Squishling` DSL that makes a class's methods *elastic*: each call either runs the method's Ruby
  implementation or sends its inputs through an LLM via [RubyLLM](https://rubyllm.com) 2.x, and both paths return
  the same strict-schema-validated, typed result. `squishling`, `instructions`, `output_schema`, `squish_when`,
  `squish_context`, `squish`, `squish_fallback`, and `result` (alias `squishling_result`). (#1)
- Per-input routing: a `squish_when` predicate chooses Ruby or the LLM per call, and a method that is missing or
  raises `NotImplementedError` goes to the LLM automatically. `squish :name, ...` squishes methods other than
  `call`, with per-method `instructions`, `output_schema`, `model`, `provider`, `params`, `when`, and
  `fallback`. (#1)
- Strict output schemas only, from a Schematist DSL block, a `Schematist::Schema` subclass, or a raw JSON Schema
  Hash. Object schemas become `Data` result classes with `squished?`, `to_h`, and `[]`; `optional` expresses "not
  provided" while keeping every key required. `strict: false` raises `ConfigurationError`. (#1)
- Validation of everything that comes back, using `json_schemer`: LLM output, deterministic returns, and fallback
  returns. Invalid LLM output is re-asked with the validation errors, up to `max_retries` (default 1). (#1)
- Failure handling through the `Squishling::Error` taxonomy: `ConfigurationError` (never retried or passed to a
  fallback), `InvalidOutputError` (with `errors`, `raw`, and `attempts`), and `LLMError` (original exception as
  `cause`). `squish_fallback` decides what to return when the LLM can't deliver. Exceptions raised by your own
  Ruby code are never wrapped. (#1)
- `Squishling.configure` with `default_model`, `default_provider`, `default_params`, `max_retries`, and `logger`.
  The model resolves per call, per method, per class, then universally, then RubyLLM's default. Naming a
  `provider:` next to a model lets you use models missing from RubyLLM's registry. (#1)
- Layered generation params (`temperature`, `max_output_tokens`, `thinking`, and any provider-specific key) that
  merge key by key across universal, class, and method levels. Keys that Squishling owns (model, messages,
  structured-output format, tools, streaming) are rejected. (#1)
- Opt-in context: the LLM sees only method arguments and the `squish_context` values you name, never instance
  variables wholesale. Fiber-local routing state and mutex-guarded caches keep it thread- and fiber-safe. (#1)
- `squish!`, which hands the current call to the LLM from inside the Ruby implementation, typically from a
  `rescue`. Optional per-call `context:`, `append_instructions:`, `instructions:`, `model:`, `provider:`, and
  `params:`; the output schema can't be overridden, and a declared `squish_fallback` still applies. Exceptions
  passed in `context:` are sent as their class and message only. (#3)
- `append_instructions`, which adds sections to the system prompt at the class, subclass, `squish` method, or
  per-call level. A section can be a String, a Proc, or a class, module, or method rendered as its Ruby source
  (read with Prism, a Ruby default gem, so there is no new runtime dependency). `false` drops the sections
  declared above it. Appended source is sent to your provider. (#3)
- Live end-to-end examples in `examples/` for Anthropic Claude and OpenAI, including `squish!` scenarios. They need
  real API keys and are not part of the packaged gem. (#1, #3)
- Documentation: configuration, routing, output schemas, and failure handling guides under `docs/`. (#1, #3)
