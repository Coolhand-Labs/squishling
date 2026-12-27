# Translating the Ruby reference into a target-language spec

How to turn the [Ruby reference spec](ruby-reference.md) into a spec for another language, and how to check that the
result is faithful. It was applied to [Java](java.md), [C#](csharp.md), [Python](python.md), and
[TypeScript](typescript.md), and it is the process for any language after them.

Read the reference first. This guide uses its IDs: `F-*` for features, `INV-*` for invariants, and the tiers Core,
Extended, and Ruby-only.

## 1. The goals every implementation is judged against

1. **Native.** It feels like the language, not like Ruby with different keywords.
2. **One atomic unit.** A single declaration owns the purpose, schema, routing, policy, and implementation, in the
   form that gives the most utility in that language (a class in Ruby).
3. **Readable.** A reader who has never seen Squishling can tell what a unit does and when it uses the LLM.
4. **Ecosystem-friendly.** It works with the language's build, test, DI, logging, tracing, and web-framework
   conventions without a fight.
5. **Faithful.** It preserves every invariant. An implementation that is nicer but breaks `INV-xx` is not Squishling.
6. **Lean.** Its required dependencies are as few as sensible (P10).

When the goals conflict, the order is: **faithful (5) > native (1) > lean (6) > the rest.**

## 2. Principles

| # | Principle | In practice |
|---|---|---|
| **P1** | **Preserve invariants, not syntax.** | Every `INV-xx` holds in every implementation. A feature's *form* may change completely. Its *semantics* may change only where the spec says so. |
| **P2** | **One declaration owns everything.** | The unit is whatever construct the language makes natural, but it always holds purpose, schema, routing, policy, and implementation together (section 3). |
| **P3** | **A shared intermediate model.** | Every front end (annotations, attributes, decorators, builders) lowers to one language-neutral `Definition` (section 4). The runtime sees only the Definition, so there is one routing, escalation, and validation engine per language. |
| **P4** | **The type is the schema.** | The result type (record, model, Zod object) is the source of the strict JSON Schema. Nullable means `optional`. Every key is required, and extra keys are forbidden (INV-01). Unions of objects become sealed or tagged types with a required `type` discriminator (F-SCHEMA-12), and a non-object root is wrapped by the engine (F-SCHEMA-13). |
| **P5** | **Make the ambient explicit.** | Ruby's `squish!`, `instance_exec`, and keyword-introspected procs depend on dynamism. Implementations use typed parameters: a `Handoff` object, a typed `Inputs` value, a typed `Result` passed to a validator. |
| **P6** | **Keep the hardening workflow.** | A unit with no implementation sends every call to the LLM. Adding code, then narrowing `when`, never changes a caller (F-ROUTE-08). If a design breaks this, it is wrong. The test is that the Stage A to Stage B diff is **purely additive**. It does not require one member: an implementation may keep the contract (the LLM-only signature) and the hardened code as separate members (as Java and C# do), so a handoff can be a real parameter. |
| **P7** | **Native errors and async.** | The error hierarchy and the adapter-classifies / core-manages line are preserved (INV-03, INV-08). Errors are exceptions by default. Async follows the language's norm. Callbacks run on the caller's context (INV-21). |
| **P8** | **One native adapter first.** | Core has no provider SDK. The initial scope has one provider adapter, the native OpenAI-compatible one, built and maintained with the implementation. Ecosystem adapters can come later, as separate, optional packages (INV-02, INV-26). |
| **P9** | **Tier honestly.** | Every `F-*` gets a tier in the implementation. Anything that rests on Ruby dynamism is reshaped, deferred to Extended, or marked Ruby-only, with the reason stated. |
| **P10** | **Minimal required dependencies.** | See section 7. |
| **P11** | **The wire is the contract.** | The prompt, `arguments` keys, and strict schema are identical across languages (reference, section 15). Source-level naming is native, but the **wire name** is the name the author declared, and the default is `snake_case`. |

## 3. Choosing the atomic unit (P2)

The question is not "what is Ruby's class in language X?" but "what single declaration gives the most utility
here?" The test: *can one reader see the purpose, the schema, when the LLM is used, and what happens on failure,
in one place, without chasing indirection?*

| Language | Unit | Why |
|---|---|---|
| Ruby (baseline) | class with `include Squishling` | Open classes, class-level DSL, `Data` results. |
| Java | **annotated interface (or abstract class)**; an annotation processor generates the implementation | Java has no runtime function declarations, but it has annotations and records. An abstract method is the "no implementation" state, and a `default` method is the implementation (the hardened path). This is the Retrofit / Spring Data shape that Java developers already read. |
| C# | **`partial` class with `[Squish]` partial methods**; a source generator completes them | A `partial` method with no body is the "no implementation" state. Source generators are AOT- and trimming-safe where reflection is not, and attributes are the idiom. |
| Python | **a decorated typed function**; an optional class for shared policy and inheritance | Python's natural unit is the function. A signature is the input schema and a return annotation is the output schema. Companions attach with decorators. |
| TypeScript | **a `squish({...})` definition returning a typed function** | TS types are erased, so the schema must be a runtime value (Zod). An object literal reads as the declaration, and the return is a typed async function. |

Where the unit isn't a class, **the class-level features (shared policy, inheritance, instance state) still have to
be reachable.** Each spec gives the "shared policy" construct (a base interface, an `abstract` base class, a
`SquishDefaults` object, or a class form) and the instance-state story for `squish_context`.

## 4. The Definition: one intermediate model (P3)

Ruby already separates the DSL from the engine (`ClassMethods` builds a `Definition`, and `Layering#overlay` merges
levels). Every implementation keeps that seam. **An implementation's surface is a front end onto the Definition.**

Language-neutral fields (the JSON form is the one used by the conformance suite, section 8):

| Field | Meaning |
|---|---|
| `label` | `"Unit#method"`. It prefixes errors and keys the rotation counts. |
| `purpose`, `appendToPurpose[]` | Strings, or callables (not JSON-serializable, so the suite uses Strings). |
| `outputSchema` | The strict JSON Schema, derived from the result type. |
| `escalation[]` | Steps: `{ model, attempts, priority?, rotate?, includeWhen?, provider?, adapter?, params?, cache?, forwardRejected?, retryTemperature? }`. |
| `params`, `cache`, `harness {type, options}` | Resolved per the layering rules. |
| `predicate`, `fallback`, `validator`, `fieldValidators` | Callables. |
| `sanitizers[]`, `contextNames[]`, `rescues[]` | |
| `squawk`, `squawkOn`, `budget {output, input}`, `apprentice`, `callId` | |
| `experiments[]` | Extended. |

The front end may add convenience, such as a fluent builder next to annotations. **It may not add semantics the
Definition cannot express.** If a feature needs a new Definition field, that is a reference-spec change, not a
implementation-local one.

Layering is implemented once per language as an `overlay` over the Definition and follows F-LAYER exactly: replace
for model/escalation and harness, key-by-key for params, limit-by-limit for budgets, and per-key resolution for
`squawk` / `squawk_on`.

## 5. Mapping Ruby constructs

The columns are the *mapping rule*. Each language spec records its concrete form in its feature table.

| Ruby construct | Concept it carries | Translation rule | Watch for |
|---|---|---|---|
| `include Squishling` | F-DECL-01 | The unit (section 3). | The unit must work with the language's DI and test conventions. |
| `purpose "..."` / `purpose { }` | F-DECL-02 | A string attribute or argument. A callable is a function of the typed inputs (and instance state). | A docstring or XML doc is a tempting purpose, but it must not be the *only* way: docs are stripped by tooling. |
| `output_schema do ... end` | F-DECL-03 | **The result type** (P4). A DSL block is replaced by a record, model, or Zod object. A raw JSON Schema path is kept at Extended. | Nullable vs. optional (P4). Enums as native enums. Descriptions as annotations or metadata. |
| `def call(**kwargs)` | F-DECL-04 | A function with typed parameters. Inputs reach callbacks as a typed `Inputs` value (a record of the parameters). | Wire names (P11). Positional parameters get their declared names. |
| no body / `raise NotImplementedError` | F-ROUTE-02 | The native "no body" form: an abstract method, a bodyless `partial`, a `...` body, or an omitted `run`. | Don't make "no implementation" a runtime exception the implementation has to catch. |
| `squish_when { \|x:, **\| }` | F-ROUTE-01 | A predicate `(Inputs) -> bool`. | It is evaluated before the implementation, and it receives the *raw* inputs (F-INPUT-03). |
| `squish!(...)` | F-ROUTE-03 | A `Handoff` value injected into the implementation (a parameter, or a context argument). Calling it returns the typed result. | The rule "only beneath a squished method, never from a fallback" is enforced by *scope*: the handle exists only there. |
| `squish_rescue Err` | F-ROUTE-04 | A list of exception types on the unit. | Same refusals: only ordinary exception types, never Squishling's own, never the stub exception. |
| `squish_validate { \|result, **\| }` | F-VALID-01 | `(Result, Inputs) -> messages`. | Return type: none / one message / many. |
| `squish_fallback { \|error, **\| }` | F-FAIL-07 | `(SquishError, Inputs) -> Result-or-raw`. The raw form is validated (INV-04). | The error parameter type is the union of the two catchable families. |
| `squish_context :tier` | F-DECL-06 | Explicitly named members or accessors on the instance, or a typed `context` argument. **Never reflection over all fields** (INV-16). | A field name vs. a wire name. |
| `squish_sanitize` | F-INPUT-03 | A callable `(node, path, reject) -> node`. | Offered *data nodes*, never keys. Keep the "return replaces the node" rule. |
| `squishling model:, escalation:, ...` | F-DECL-07 | A typed options object or annotation arguments. | Enums for `squawk_on`, harness type, `cache`. |
| `escalation: [{...}, "m"]` | F-MODEL-* | A list of typed `Step`s. A bare model name is a shorthand constructor. | No Hash-with-optional-keys: use named parameters or a builder. |
| `harness: :judged_squishsum` | F-HARN-* | An enum for the built-ins, a registered name for custom ones, and a typed options object. | |
| `Squishling.configure { }` | F-CONF-01 | A typed config object, set once at startup (DI-friendly). | Immutable after startup where the language allows it. |
| `Squishling.register_harness` | F-HARN-06/07 | The same registry, taking a class or a lambda. | Thread-safe. |
| `result(...)` / returned Hash | F-DECL-11 | The implementation returns the result type (or a loose map where the language allows it, which is validated). | Don't let the typed return make the validation path unreachable: a hand-built value is still checked (INV-04). |
| `result.squished?` | F-ROUTE-07 | Metadata comes from a *sibling* entry point (`…WithMeta`, `.detailed()`, `Squished<T>`), so the user's result type stays clean. | See P12 below. |
| `Data` result classes | F-SCHEMA-04 | The native record (P4). | Reserved member names (F-SCHEMA-05) become the host language's conflicts. |
| `raise` of Squishling errors | F-FAIL-01 | The same hierarchy in the native exception base. | Never wrap the user's own exceptions (INV-08). |
| fiber-local routing state | F-CONC-01 | `ScopedValue`/`ThreadLocal`, `AsyncLocal`, `contextvars`, `AsyncLocalStorage`. | Must flow across `await`. |
| `append_to_purpose self` | F-DECL-10 | Extended. Embed the source at *build time* (annotation processor, source generator, a bundler plugin) or at runtime where the language can (`inspect.getsource`). Explicit text always works. | Don't ship a fragile runtime parser. |
| `Collisions` | F-DECL-12 | A build-time or registration-time check that the unit doesn't clobber host members (INV-19). | Mostly moot in languages without open classes: state why. |
| `Squishling.verify` | F-VERIFY-01 | A runtime `verify()` *plus* a build-time or CI check where the language has one (compiler analyzers, annotation-processor errors, `pyright`/`mypy`, `tsc`). | Compile-time checks are a **bonus**. They don't replace `verify()`, because dynamic registration exists. |

### P12. Result metadata (`squished?`)

In Ruby, `squished?` is a method on the result. A typed implementation can't add one to the user's record without polluting
it. **Rule:** the default entry point returns the plain result type `T`. A sibling entry point returns
`Squished<T>` (a value plus `squished`, `callId`, `requestId`, `usage`, `model`). Both route identically. Naming per
language is in each spec.

## 6. Cross-cutting decisions every spec must record

| Topic | Decision to make | Constraint |
|---|---|---|
| **Async** | Sync, async, or both? | Follow the language's norm. Callbacks run on the caller's context (INV-21). Only provider requests of `samples` run on workers. |
| **Cancellation** | How does a caller cancel a call? | `CancellationToken`, `AbortSignal`, `context`-style deadlines, or `Future.cancel`. Cancellation never leaves a budget or rotation count inconsistent. |
| **Errors** | Exception base and names. | One hierarchy mirroring the reference's taxonomy. Names follow the language (`…Exception`, `…Error`). |
| **Result vs. exception** | Exceptions by default. | A `Result`-style API is allowed *in addition* where idiomatic, never instead. |
| **Naming** | Casing, and whether to drop the `squish_` prefix. | Brand words stay (`Squishling`, `squish`, `squawk`, `harness`, `apprentice`, `experiment`, `escalation`). The prefix is dropped where a namespace supplies it (`when`, `validate`, `fallback`). |
| **Wire names** | How a native member name maps to its wire name. | P11. Declared name, default `snake_case`, with an explicit override. |
| **Strictness derivation** | How is the strict schema derived from the type? | INV-01, everywhere. Specify how nullable, enums, unions, nested types, and recursion map, and what is refused. |
| **Validator** | Which JSON Schema validator, and why? | It must satisfy INV-05 (ECMA-262 `pattern`, `$ref`, local-only keywords). See P10. |
| **Source-as-context** | Is F-DECL-10 supported? | Extended, with the build-time mechanism named. |
| **Secrets** | What is the `Secret` type? | No serializer or `toString` can emit it (INV-27). |
| **Testing** | What is the fake adapter's idiom? | A real adapter (INV-25), with no mocking library required. |
| **Observability** | Which standard hook (OpenTelemetry, `ILogger`, SLF4J, `logging`)? | An optional package. The `squawk` hook is the core mechanism. |
| **Frameworks** | Which DI and web integrations are Extended? | Optional packages only. |
| **Minimum runtime** | The oldest version supported. | Chosen for the features the implementation relies on (records, source generators, async, ESM). |

## 7. Dependency policy (P10)

Ruby's runtime depends on two libraries, `schematist` (schema DSL) and `json_schemer` (validation), and nothing
provider-specific. `ruby_llm` is optional. Implementations follow the same shape.

**Order of preference for anything the implementation needs:**

1. **The standard library or platform** (HTTP client, JSON, async, regex, context-local storage).
2. **One small, well-maintained, widely used library** whose absence would weaken a security invariant or change
   semantics.
3. **A separate optional package** (later ecosystem adapters, framework integrations, OpenTelemetry, test helpers).

**The test for a required dependency.** It stays only if *dropping it* would do one of these:

- weaken a security invariant (INV-01 strict validation, INV-05 local validation, INV-27 secrets), or
- change semantics (for example, ECMA-262 `pattern`, `$ref` resolution, integer coercion), or
- force the implementation to ship hand-written code for a hard, security-relevant problem (a JSON Schema validator is the
  clear case: a hand-rolled one is a larger risk than the dependency).

**Never in core:** a provider SDK, or an HTTP client library. The OpenAI-compatible adapter uses the platform's HTTP
client (INV-02, INV-26).

**Each spec contains a "Dependency budget" table:** every required dependency, why it is needed, the alternative
considered, and the invariant it protects. A required dependency without a row is a review failure. The same table
lists every optional package, so a user can see what each one buys.

**Build-time dependencies** (annotation processors, source generators, type-checker plugins) are not runtime
dependencies, and they must not appear in the runtime classpath, assembly, or `node_modules` of a deployed app.

### Adapters every implementation ships

**The initial scope is one provider adapter: the native OpenAI-compatible one.** It is built and maintained with the
implementation, as part of core. Nothing else is needed to use Squishling end to end.

| Adapter | Where | Notes |
|---|---|---|
| **OpenAI-compatible** (F-ADAPT-07) | **In the core package of every implementation**, built and maintained with it | The only provider adapter in the initial scope. It is built on the platform HTTP client, so it costs no dependency. It reaches OpenAI, Ollama, vLLM, LM Studio, Together, Groq, and any server that speaks Chat Completions. |
| **Scripted test adapter** (F-TEST-01) | The implementation's optional test-support package | A real adapter (INV-25). Not a provider adapter. |
| **Your own** | Yours | One method, plus the registry (F-ADAPT-03). |
| **Ecosystem adapter** (F-ADAPT-08) | **Later, not in the initial scope** | A thin wrapper over a language's dominant LLM client, as a separate, optional package. Ruby has one (RubyLLM). Other implementations may add one on demand, and the specs record only candidates, never a commitment. |

The adapter contract, error classification, `Secret` handling, response caps, and HTTPS rules (F-ADAPT-01 to F-ADAPT-07)
are identical in every implementation. Only Ruby also has other adapters today (RubyLLM, and the device- and CLI-specific `squishling-apple_fm` and
`squishling-claude_code`, separate gems); an implementation may add its own later in the same way, as optional packages.

### Tooling and style every implementation defines

The Ruby gem is held to one command, `bundle exec rake` (RSpec, then RuboCop), plus CI gates for duplication and
complexity. Every implementation spec states the equivalent in its own ecosystem, in a **Tooling and style** subsection of section 13
(a table, plus the configuration it implies). Tooling is **development-only**: none of it is a runtime dependency (P10, INV-26).

**Rules**

- **Follow the ecosystem's canonical style, not a house style.** Use the language's dominant formatter with its default or
  most common profile, so a contributor finds nothing surprising. Indentation, line width, import order, and naming are
  whatever that formatter and the language's style guide say, and every code block in the spec is written as the formatter would
  leave it (a snippet is never indented by hand to look nice).
- **The formatter is enforced, not advised.** CI runs it in check mode and fails on a diff. There is one formatter per implementation, and no
  second tool may disagree with it.
- **Static analysis is strict from day one.** Warnings are errors in CI, nullability and type checking are on at their strictest
  supported level, and each suppression carries a reason.
- **The test pyramid is fixed**: unit tests on the scripted adapter (F-TEST-01, no provider calls, no network), the shared
  conformance suite (section 8) run by the implementation's own test framework, property or fuzz tests for the parts that parse model
  output (the reply parser, the strict-schema validator, `pattern`), and live provider tests kept apart from CI like Ruby's
  `examples/`. Coverage is measured, and the implementation sets a floor it never lowers to get green.
- **A duplication and complexity gate** is the equivalent of Ruby's exhale step, with a named tool and threshold.
- **Supply chain**: lockfiles committed where the ecosystem has them, a dependency audit in CI, and a license check. The CI matrix runs the
  minimum supported runtime and the latest, and the packaged artifact is built and smoke-tested from a clean checkout.
- **Docs are tested**: snippets in the README and the docs are compiled or type-checked in CI, so they cannot rot.
- **One command**: a single documented command runs format check, lint, build, and tests (the implementation's `rake`).
- **Never** delete an assertion, skip a test, or rescue-and-swallow to get green (the same rule as Ruby's `AGENTS.md`).

**What each implementation's table must name**

| Concern | Must be stated |
|---|---|
| Formatter | The tool, its profile, line width, indentation, and the check-mode command |
| Linter and static analysis | The tools, their strictness, and where suppressions are recorded |
| Type and nullability checking | The compiler or checker flags |
| Test framework | The runner, assertion style, and how the scripted adapter is installed |
| Property or fuzz tests | The tool and the targets |
| Conformance runner | How the shared fixtures are loaded and run |
| Coverage | The tool and the floor |
| Duplication and complexity | The tool and the thresholds |
| Supply chain | Lockfile, audit, and license tooling |
| CI matrix | Minimum and latest runtimes, and operating systems |
| One command | The single check command |

## 8. Conformance: how four implementations stay one product

Every implementation must pass a **shared, language-neutral conformance suite**. A feature spec describes *what is intended*, and
the suite *proves* it, which is what keeps the implementations from drifting.

**Fixture format** (JSON, one file per case, kept in `conformance/` in a shared repo):

```json
{
  "id": "escalation.rate-limit-skips-step",
  "covers": ["F-FAIL-03", "F-MODEL-12", "INV-03", "INV-06"],
  "definition": {
    "label": "TicketTriager#call",
    "purpose": "Assign a priority and a team to a support ticket.",
    "outputSchema": { "type": "object", "properties": {}, "required": [], "additionalProperties": false },
    "escalation": [{ "model": "m1", "attempts": 3 }, { "model": "m2" }]
  },
  "inputs": { "ticket_text": "API is down" },
  "context": {},
  "script": [
    { "match": { "model": "m1" }, "reply": { "fail": "rate_limit", "retryAfter": 30 } },
    { "match": { "model": "m2" }, "reply": { "priority": "high", "team": "api" } }
  ],
  "expect": {
    "result": { "priority": "high", "team": "api" },
    "squished": true,
    "requests": [
      { "model": "m1", "attempt": 1 },
      { "model": "m2", "attempt": 1, "conversation": "new" }
    ],
    "errors": []
  }
}
```

- `expect` can name an error class (the taxonomy's names, not the language's) and its attributes.
- `expect.requests[]` can assert the exact system prompt, the user-message JSON (the wire format), and the strict
  schema sent, so wire parity is tested, not assumed.
- The harness in each implementation loads the Definition, installs the scripted adapter, runs the call, and diffs `expect`.
- Every `F-*` and `INV-*` marked Core must be covered by at least one case. Extended features are covered as they ship.
- An implementation may add its own cases, but it may not skip a shared one. A shared case that an implementation cannot express is a
  reference-spec bug, to be fixed in the reference.

**Fingerprint parity** (experiments and apprentice mode): the arm-assignment hash and the fingerprint digest are defined in the
reference (F-EXP-02), so one unit gets the same arm in every implementation. Fingerprints match across implementations only for declarative
settings, because a callable is fingerprinted by where it is defined. This is Extended, but it constrains Core:
Definition fields must serialize deterministically.

## 9. Procedure: writing an implementation spec

1. **Inventory.** List every `F-*` and `INV-*` from the reference. This is the table of contents of the implementation's
   feature table.
2. **Choose the unit** (section 3), the shared-policy construct, and the instance-state story. Write the one-paragraph
   rationale.
3. **Write the canonical scenario** (reference, section 2) in the implementation's syntax, at Stage A, Stage B, and the handoff
   variant. If the Stage A to Stage B diff isn't *additive*, the design fails P6.
4. **Map every feature** to its form, a tier, and any note. A feature that is dropped or reshaped must say why.
5. **Derive the schema** (P4): nullable, enums, unions, nesting, recursion, descriptions, constraints, and the
   refusals (what the type system can express that INV-01 forbids).
6. **Specify the cross-cutting decisions** (section 6).
7. **Fill the dependency budget** (section 7), justifying every required row against an invariant, and **the tooling and style table** (section 7), so the implementation's formatter, linters, tests, and one check command are decided before code exists.
8. **State how each invariant is satisfied.** One line per `INV-xx`.
9. **Record deviations and open questions.** A deviation changes a semantic. An open question is a decision not yet
   made.
10. **Run the checks** (section 10).

## 10. Review checklist (the gate for an implementation spec)

- [ ] Every `F-*` and `INV-*` appears, with a tier. No ID is missing and none is invented.
- [ ] The canonical scenario appears at Stage A and Stage B, and the diff is additive.
- [ ] One result type from both paths is shown to hold (INV-04), including a hand-returned value.
- [ ] The schema derivation refuses what INV-01 forbids, and says how.
- [ ] Unions of objects carry the `type` discriminator (F-SCHEMA-12), and non-object roots are wrapped by the engine (F-SCHEMA-13).
- [ ] Every required dependency has a justification row, and no provider SDK or HTTP client is required.
- [ ] Async and cancellation are specified, and callbacks run on the caller's context.
- [ ] The error hierarchy mirrors the taxonomy, and the user's exceptions are not wrapped.
- [ ] The test story is a real adapter, with no mocking library required.
- [ ] A Tooling and style table names every item in section 7, and every code block in the spec is formatted as that formatter would leave it.
- [ ] Wire parity: prompt, `arguments` keys, and strict schema match the reference.
- [ ] Deviations and open questions are listed, and none is hidden in prose.

## 11. Other high-level considerations

These are the issues beyond the five stated goals that an implementation must not ignore.

- **Type erasure and reflection limits.** Java generics erase, so a result type needs a `Class` token or generated
  code. TS interfaces vanish at runtime, which is why Zod is the schema. C# trimming and native AOT break reflection,
  which is why source generators are the primary mechanism.
- **Drift.** Four implementations of one engine diverge unless something enforces parity. The conformance suite
  (section 8) is that thing. Treat it as a first-class product, not a test detail.
- **Security parity.** `Secret` handling, no model output in errors, and no credentials in `toString`/`repr`/`JSON`
  are invariants (INV-09, INV-27), and the easiest to break by accident in a new language. They get tests in the suite.
- **Concurrency models differ.** Virtual threads, `Task`, `asyncio`, and the event loop each change what "only provider
  requests run on workers" means. Spell out the guarantee, not the mechanism.
- **Cancellation and timeouts.** Ruby's threads are cheap to abandon. A cancelled call must leave tallies and
  rotation counts consistent.
- **Distribution.** Maven Central, NuGet, PyPI, and npm each have naming, signing, and provenance conventions.
  Core (with its OpenAI-compatible adapter) and any later adapter are separate artifacts. Versions track the **spec version** (a shared number), with
  per-implementation patch levels.
- **Positioning against neighbors.** Instructor, BAML, Semantic Kernel, Spring AI, LangChain4j, and the Vercel AI SDK
  all do structured output. Squishling's differentiator is the *hardening workflow* (code as a cache for AI judgment),
  escalation, and experiments. Specs should say how Squishling relates to these libraries. Initially it
  talks to providers through its own OpenAI-compatible adapter, and a later ecosystem adapter could sit *on top of* a client
  instead of competing with it.
- **Observability.** OpenTelemetry (or the language's standard) as an optional package. `squawk` remains the core
  mechanism.
- **Docs and tooling.** IDE autocomplete, jump-to-definition, and error messages are part of "native". A design that
  hides the unit's schema behind runtime magic fails the readability goal.
- **Governance.** A reference-spec change is a cross-implementation change. It needs a version bump of the spec, a conformance
  case, and a note in each implementation's deviations.
