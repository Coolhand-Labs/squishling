# Squishling for Swift: port spec

The Swift port of [Squishling](../../README.md). It is written against the [Ruby reference](ruby-reference.md) and follows
the [translation guide](translation-guide.md). Feature IDs are `F-AREA-NN`; invariants are `INV-NN`. Every snippet is
**illustrative**: package names, product names, URLs, and diagnostic ids (`SQZ####`) are placeholders, and no library code
exists yet. The snippets were syntax-checked with `swiftc -parse` and formatted and linted with `swift format` (Swift 6.4, the profile in
section 13.6); macro-dependent code cannot be type-checked without the library, so semantics stand on this document, not on a compiler.

Priority when goals conflict: faithful to the invariants > native to Swift > lean > the rest.

Targets: Swift 6.0+ (6.2 recommended), SwiftPM, Swift 6 strict concurrency, Apple platforms (macOS 13, iOS 16, tvOS 16,
watchOS 9, visionOS 1), Linux (server-side Swift: Vapor, Hummingbird), and Windows (best effort, Extended).

## 1. Design goals and idioms

| Goal | What it means in Swift |
|---|---|
| Native | Structs, enums with associated values, `async throws`, `Sendable`, `TaskLocal`, attached macros, `Codable`-compatible naming, `callAsFunction`. No Ruby-shaped DSL in strings or closures where a type or a macro argument works. |
| One atomic unit | One `struct` (or `final class`) carrying `@Squishling` holds the purpose, result type, routing, policy, and code, in one declaration (section 2). |
| Readable | Declarations are macro attributes with typed arguments. Behavior is ordinary methods you can jump to. The schema is a struct you can read, and "Expand Macro" in Xcode shows everything generated. |
| Swift ecosystem | SwiftPM, swift-testing and XCTest, `os.Logger` and swift-log, OpenTelemetry-Swift, Vapor and Hummingbird, SwiftUI view models, Apple's on-device `FoundationModels`, Linux via `FoundationNetworking`. |
| Lean | **Zero required third-party runtime dependencies.** Only the platform (`Foundation`) is used. swift-syntax is a build-time-only dependency of the macro target (section 13). |
| Faithful | Every `INV-xx` holds (section 14). Where the Swift type system can enforce a rule at compile time (INV-01 for result types, INV-16 for inputs, INV-19), it does, and `verify()` still exists for dynamic cases. |

Idioms adopted, each with the reason:

- **Macros over reflection.** Swift has no annotation processing and `Mirror` is slow, lossy (no types for generics, no
  attributes), and unavailable to a strict schema. Attached macros read the declaration's syntax and emit the schema, the
  JSON reader and writer, and the `Definition`. **No runtime reflection (`Mirror`) is used anywhere.**
- **Protocols compose the schema.** The macro does not need type information. It emits `Priority.squishSchema(...)` for a
  property of type `Priority`, and the compiler resolves it. A type with no conformance (a `Dictionary`, `Any`) is a
  compile error. That is INV-01's refusal list, enforced by the type checker.
- **Types are the schema (P4).** `struct` and `enum` results, `Optional` for nullable, enums with associated values for unions.
- **No ambient `squish!` (P5).** Handoff is a `Handoff<R>` parameter. Hook methods take the inputs they want **by label and
  type**, which the generated thunk passes through the compiler.
- **Async only.** A call is I/O, so the entry point is `async throws` (deviation D-1). Cancellation is `Task` cancellation.
- **Exceptions, not results (P7).** Swift's `throws` is the idiom. A `Result` API is not offered. Typed throws is not used in the
  public API, because user callbacks throw arbitrary errors that must propagate unwrapped (INV-08).
- **Naming.** Swift API Design Guidelines in source. Wire names stay the declared `snake_case` (P11) through one naming
  policy (section 5.7). Brand words stay: Squishling, Squish, Squawk, Harness, Apprentice, Experiment, Escalation.

## 2. The atomic unit

**Decision: a `struct` (or `final class`) annotated with the attached macro `@Squishling`. Its entry points are bodyless
methods marked `@Squish("purpose")`, whose bodies the macro supplies. Hardened code is a separate method marked
`@SquishImpl`. Hooks are ordinary methods marked `@SquishWhen`, `@SquishValidate`, `@SquishFallback`, and so on.**

Swift 6.0's function-body macros (SE-0415) are the enabling feature: a `@Squish` method may have no body, and the macro
writes the routing call. A bodyless method is the native "no implementation" state (F-ROUTE-02).

| Question | Where the reader looks |
|---|---|
| Purpose | the `@Squish("...")` argument |
| Schema | the method's return type (a `@SquishResult` struct, one jump away) |
| When the LLM is used | no `@SquishImpl` means always. `@SquishWhen` narrows it. A `Handoff` parameter gives up mid-method. |
| What happens on failure | `@SquishFallback`, plus the typed `SquishFailure` it receives |
| Policy | `@Squishling(...)` arguments: `escalation:`, `params:`, `cache:`, `harness:`, budgets, `squawk:` |

**Why the implementation is a separate member (P6).** A body macro replaces or supplies *the* body. If the user wrote the
body, routing, validation of the return, and the fallback would move into user code, and "no body means LLM" would be lost.
A separate `@SquishImpl` keeps the Stage A declaration untouched, so Stage A to Stage B is **purely additive**, and it makes
the handoff a real parameter. The alternatives:

| Alternative | Rejected because |
|---|---|
| A function-first form (`let triage = squish(...) { input in ... }`, or a result-builder body) | Swift types are static, so a free function cannot get an inferred input struct and a derived schema without a macro anyway. It scatters the unit across a global, and it has no `self` for `squish_context` or shared policy. It survives as the **macro-free builder** (section 7.5), the same Definition for dynamic cases. |
| A protocol with default methods and a runtime proxy | Swift has no runtime proxy generation (no `DispatchProxy`, no `Reflection.Emit`). |
| Property wrappers (`@Squish var triage: ...`) | A wrapper cannot be `async throws`-callable with labeled arguments and a typed input struct. |
| Freestanding body macro (`{ try await #llm }`) | Stage B would edit the Stage A body. It is the **fallback** if the bodyless form is not accepted by the toolchain (open question Q-1). |

**What the macros do.** `@Squishling` is a member and extension macro. It reads the type's own members, pairs hooks with
entry points, and emits: a `SquishUnit` conformance, one `static let` Definition per entry point, a generated `Inputs` struct
per entry point (`TriageInputs`), and typed hook thunks. `@Squish` is a body macro (it writes the routing call) and a peer macro
(it writes the `…Detailed` sibling, P12). The marker macros (`@SquishWhen` and friends) check their lexical context and expand to
nothing.

**Hooks live in the unit's primary declaration.** A macro sees only the declaration it is attached to, so a hook in an
`extension` would be invisible. A marker macro that finds itself in an extension is a compile error (`SQZ0013`), so a hook is
never silently ignored. Long units use `// MARK:`. This is a stated limit (deviation D-8); it also serves the goal that one
reader sees the whole unit in one place.

**Pairing rule.** With one `@Squish` method, hooks pair to it. With several, each hook names its method:
`@SquishWhen(for: "triage")` (`SQZ0007` otherwise).

**Shared policy (the construct Ruby gets from a base class and the config).** A `SquishPolicy` value, layered by the same
`overlay` as everything else (F-LAYER):

```swift
extension SquishPolicy {
    static let support = SquishPolicy(
        escalation: [Step("claude-haiku-4-5", attempts: 2), "claude-sonnet-5-5"],
        params: ["temperature": 0],
        maxTotalOutputTokens: 50_000
    )
}

@Squishling(policies: [.support], params: ["temperature": nil])  // nil unsets an inherited key
struct BillingTriager {
    // ...
}
```

`policies:` lists parents base first, then the unit's own arguments overlay them (F-DECL-08, F-LAYER-06). Process-wide
defaults are the global level (`Squishling.configure`). Class inheritance (`open`/`override`/`super`) is an Extended addition
for non-`final` classes: `super.triage(...)` is one call (F-ROUTE-05).

**Instance state for `squish_context` (F-DECL-06, INV-16).** Explicit and named: `@SquishContext` on a stored property. The
macro reads only the named members, never `Mirror`. The wire key is the snake_case name (`customerTier` becomes
`customer_tier`) unless `@SquishContext(wire:)` says otherwise. Each value must conform to `SquishInputValue` (section 9) and is read on the
caller's task when the call starts. Units are `Sendable` (`SquishUnit` refines it), so Swift 6 checks that the state is safe to share.

**Getting the runtime.** The generated code finds the engine (`SquishRuntime`: adapters, config, rotation counts) in this order:

1. The task-local scope: `try await Squishling.withRuntime(rt) { ... }`. Vapor and Hummingbird middleware wrap a request in it, and the test helpers use it, so parallel tests never collide.
2. The process default: `Squishling.configure { ... }`, set at startup.

With neither, the call throws `ConfigurationError`. So `TicketTriager(customerTier: "free")` works in a script, and a server needs no constructor
injection (open question Q-9).

**Every front end lowers to one `Definition` (P3).** The macros and the builder (section 7.5) both produce an immutable,
`Sendable` `SquishDefinition`. The engine (routing, escalation, validation, budgets) sees only the Definition, and
`SquishPolicy.overlay` implements F-LAYER once. The Definition also decodes from the conformance suite's JSON.

## 3. Canonical example

The reference scenario, Stages A and B and the handoff variant.

### Stage A: zero code

```swift
import Squishling

@SquishResult
enum Priority: String {
    case low, medium, high  // wire: "low" | "medium" | "high"
}

@SquishResult
struct Triage: Equatable {
    var priority: Priority
    var team: String
    @Field(description: "Anything unusual, or null.")
    var note: String?  // Optional: nullable, key still required
}

@Squishling(
    escalation: [Step("claude-haiku-4-5", attempts: 2), "claude-sonnet-5-5"],
    params: ["temperature": 0],
    maxTotalOutputTokens: 25_000
)
struct TicketTriager {
    @SquishContext let customerTier: String  // sent under "context"

    @Squish("Assign a priority and a team to a support ticket.")
    func triage(ticketText: String) async throws -> Triage

    @SquishValidate  // runs on schema-valid LLM output only
    func enterpriseNeverLow(_ result: Triage) -> Check {
        customerTier == "enterprise" && result.priority == .low ? "enterprise tickets are never low" : .ok
    }

    @SquishFallback  // absorbs InvalidOutputError and LLMError
    func fallback(_ failure: SquishFailure) -> Triage {
        Triage(priority: .medium, team: "support", note: nil)
    }
}
```

```swift
let triager = TicketTriager(customerTier: "enterprise")
let triage = try await triager.triage(ticketText: "Checkout is down")  // Triage
let priority = triage.priority  // .high

let detailed = try await triager.triageDetailed(ticketText: "Checkout is down")  // P12 sibling
let wasSquished = detailed.isSquished  // true
```

### Stage B: hardened (additive)

Nothing above changes. These members are added to the same declaration, and callers do not change:

```diff
 struct TicketTriager {
     ...
+    private static let routine = ["password reset", "invoice copy"]
+
+    @SquishWhen  // decided BEFORE the implementation runs
+    func needsModel(ticketText: String) -> Bool {
+        !Self.routine.contains { ticketText.localizedCaseInsensitiveContains($0) }
+    }
+
+    @SquishImpl  // the deterministic path
+    func triageRoutine(ticketText: String) -> Triage {
+        Triage(priority: .low, team: "support", note: nil)
+    }
 }
```

Both paths return `Triage`. A hand-built value is round-tripped through the schema (INV-04, section 5.9), so a
`triageRoutine` that returns a `team` breaking a `@Field(minLength:)` throws `InvalidOutputError` instead of slipping through.

### Handoff variant (`squish!`)

```swift
@SquishResult
struct InvoiceData {
    var invoiceNumber: String
    var total: Decimal
}

@Squishling(model: "claude-sonnet-5-5")
struct InvoiceReader {
    @Squish("Extract the invoice number and total from a vendor document.")
    func read(vendor: String, document: String) async throws -> InvoiceData

    @SquishImpl
    func parse(vendor: String, document: String, handoff: Handoff<InvoiceData>) async throws -> InvoiceData {
        do {
            let invoice = try VendorFormats.parser(for: vendor).parse(document)
            return InvoiceData(invoiceNumber: invoice.number, total: invoice.total)
        } catch let error as ParseError {  // anything else propagates unwrapped (INV-08)
            // The error is sent as class and message only.
            let options = HandoffOptions(
                appendToPurpose: ["The parser failed; the error is in the context."],
                context: ["parse_error": ErrorContext(error)]
            )
            return try await handoff.squish(options)
        }
    }
}
```

The declarative form of the same `do`/`catch` (F-ROUTE-04, Extended) is
`@SquishRescue(ParseError.self, as: "parse_error", appendToPurpose: [...])` on the type, with `parse` reduced to the happy path.

## 4. Feature mapping table

Tiers: **Core** (first release), **Extended** (specified, shipped later), **Ruby-only** (mechanism not ported). A qualifier such as
"Core, reshaped" means the form changed and the notes say why. Section numbers point to this document.

### Declaration (F-DECL)

| ID | Swift form | Tier | Notes |
|---|---|---|---|
| F-DECL-01 | `@Squishling` on a `struct` or `final class` (section 2) | Core | The unit. |
| F-DECL-02 | `@Squish("purpose")`. Callable: `@SquishPurpose func purpose(...) -> String` on the unit | Core | Multi-line string literals for long text. A `///` doc comment is **never** the purpose (tooling strips it, and it would leak internal docs to a provider). |
| F-DECL-03 | The method's return type, any `SquishSchemaType` (`@SquishResult`). Raw JSON Schema: `RawSchema` (section 5.6) | Core (result types), Extended (raw) | Required for the LLM path. |
| F-DECL-04 | A method named `callAsFunction` is the default entry point. There is no `Klass.call` shorthand | Core, reshaped | `try await triager(ticketText: "...")`. A type-level `call` has no Swift convention (D-6). |
| F-DECL-05 | Several `@Squish` methods per unit, each with its own purpose, result, hooks (paired by name), and per-method arguments | Core (purpose, escalation, params, when, validate, fallback), Extended (the rest) | `@Squish("...", escalation: ..., harness: ..., cache: ..., wire: [...])`. |
| F-DECL-06 | `@SquishContext` on a stored property | Core | Named members only (INV-16). |
| F-DECL-07 | `@Squishling(...)` arguments, `SquishPolicy` values, `Squishling.configure` | Core (model, escalation, params, budgets), Extended (the rest) | Arguments are typed. A closure or a static reference is embedded verbatim. |
| F-DECL-08 | `policies: [...]` layering. `open` classes with `override`/`super` | Core (policy values), Extended (class inheritance) | Structs have no inheritance, so shared policy is a value. `super` is one call. |
| F-DECL-09 | `appendToPurpose: ["...", ...]`, or `@AppendToPurpose func` returning `String` | Extended | `inheritAppended: false` drops inherited sections. Sections add down the chain: config, policies, unit, method, handoff. |
| F-DECL-10 | `appendToPurpose: [.source(SquishSources.vendorFormats)]`, with the text generated at build time | Extended (concept), Ruby-only (Prism) | A macro cannot read other files, so a build-tool plugin embeds the named sources as constants. No runtime parser, and explicit text always works. |
| F-DECL-11 | Return the result type from `@SquishImpl`. There is no `result(...)` helper | Core | Constructing the struct is the form. Validated and re-built (INV-04). |
| F-DECL-12 | Not ported as a mechanism | Ruby-only | The compiler rejects redeclared members, and macro-added names are fixed (`…Detailed`, `…Inputs`, `__squish…`), so a clash is a build error (INV-19). `SQZ0012` covers names the compiler cannot see. |

### Routing (F-ROUTE)

| ID | Swift form | Tier | Notes |
|---|---|---|---|
| F-ROUTE-01 | `@SquishWhen func needsModel(ticketText: String) -> Bool` | Core | `true` means the LLM. Inputs are matched by label and type, any subset, and are the raw inputs (F-INPUT-03). |
| F-ROUTE-02 | A `@Squish` method with no `@SquishImpl`. The macro writes the LLM-only body | Core, reshaped | `throw`ing a `NotImplemented`-style error is **not** a route trigger and propagates as the user's error (D-2). |
| F-ROUTE-03 | A `Handoff<R>` parameter on `@SquishImpl`. `try await handoff.squish(options)` | Core | Scope is enforced by the type: no other hook can receive one. A handle used after the method returns throws `ConfigurationError`. |
| F-ROUTE-04 | `@SquishRescue(E.self, as: "name", ...)`, repeatable on the type or method | Extended | First match wins. `SquishlingError`, `CancellationError`, and `Testing` errors are refused by the macro (literal names) and by `verify()` (resolved types). |
| F-ROUTE-05 | `@TaskLocal` routing frame (section 8.3) | Core | A call from the unit's own `@SquishWhen`, `@SquishFallback`, or purpose method runs the implementation. |
| F-ROUTE-06 | The generated wrapper round-trips every deterministic return | Core | Section 5.9. |
| F-ROUTE-07 | `Squished<T>.isSquished` from the `…Detailed` sibling | Core | P12. |
| F-ROUTE-08 | Stage A to Stage B is additive (section 3) | Core | Analyzer `SQZ1001` (note) marks a unit with no `@SquishImpl` as a hardening candidate. |

### Layering (F-LAYER)

| ID | Swift form | Tier | Notes |
|---|---|---|---|
| F-LAYER-01 | `model:` and `escalation:` are **overloads** of the macros, `ModelChoice` (an enum) in values | Core | Both at once is a compile error, and a list as `model:` cannot type-check. `SQZ0004` covers the dynamic path. |
| F-LAYER-02 | `params:` merges key by key. `nil` unsets | Core | Reserved keys: `SQZ0005`, and at runtime (INV-18). |
| F-LAYER-03 | `provider:` pairs with the model of the same level | Extended | `provider:` with no model at that level: `SQZ0006`. |
| F-LAYER-04 | One resolver per setting. Harness and cache: first level wins. Budgets: limit by limit (`.unlimited` lifts one). `squawk`/`squawkOn`: separately | Core / Extended | |
| F-LAYER-05 | `HandoffOptions` has no member for the schema, predicate, fallback, validator, or sanitizers | Core | The contract is enforced by the type. |
| F-LAYER-06 | The `policies:` chain, then the unit, then the method | Core | `appendToPurpose` sections accumulate. |

### Models and escalation (F-MODEL)

| ID | Swift form | Tier | Notes |
|---|---|---|---|
| F-MODEL-01 | `model: "m"` (one attempt) or `escalation: [...]` | Core | No retry count anywhere (INV-06). |
| F-MODEL-02 | `Step("m", attempts: 2)` | Core | Default 1. A bare string is a one-attempt `Step` (`ExpressibleByStringLiteral`). |
| F-MODEL-03 | `Step(..., priority: 1)` | Extended | All steps or none (`SQZ0008`). `order:` is not carried over. |
| F-MODEL-04 | `rotate: false`. Counters in the runtime | Extended | A lock-guarded dictionary keyed by label. Per runtime, shared across tasks, not processes. |
| F-MODEL-05 | `Step("m", includeWhen: "hookName")` naming a `@SquishIncludeWhen` method (builder: a closure) | Extended | Applied before rotation. An empty call throws `ConfigurationError`. The macro checks the name exists. |
| F-MODEL-06 | `Step(..., provider: "...")` | Extended | Meaning is the adapter's. |
| F-MODEL-07 | `Step(..., adapter: "name")` | Extended | Unknown name: `ConfigurationError` when the call starts. |
| F-MODEL-08 | `params:` on the unit, the method, or a `Step` | Core | Values are `ParamValue` (a literal-expressible enum). |
| F-MODEL-09 | `cache: .system` (default), `.request`, `.off`, or `.system(options)` | Extended | Replaces the level's value. |
| F-MODEL-10 | `Step(..., forwardRejected: false)` | Extended | The 4,000-character cap is `Invoker.maxForwardedChars`. |
| F-MODEL-11 | `Step(..., retryTemperature: 0.2)` | Extended | |
| F-MODEL-12 | Engine behavior, tested by the conformance suite | Core | Same chat across a step's attempts. A repeated reply or a `RateLimitError` skips the step's remaining attempts. |
| F-MODEL-13 | `SquishlingConfig.defaultEscalation` / `defaultModel` (setting one clears the other), then the adapter's default | Core | |

### Harnesses (F-HARN)

| ID | Swift form | Tier | Notes |
|---|---|---|---|
| F-HARN-01 | `harness: .escalation` (default) | Core | |
| F-HARN-02 | `harness: .squishsum` | Extended | Two requests via `async let` (section 8.4). |
| F-HARN-03 | `harness: .judgedSquishsum(judge: Step("..."), instructions: "...")` | Extended | The judge sees the full input and both candidates, uncapped (as in Ruby). |
| F-HARN-04 | `.judgedSquishsum(judge: ..., kind: .judgment, minConfidence: 0.8)` | Extended | Needs an adapter whose `supportsJudgments` is true. |
| F-HARN-05 | `compare: "sameTeam"` naming a `@SquishCompare` method `(Triage, Triage, inputs...) -> Bool` | Extended | Runs on the caller's task. |
| F-HARN-06 | `protocol SquishHarness` written against `SquishRun<R>` | Extended | Primitives: `receiver`, `inputs`, `label`, `steps`, `stages`, `stage`, `escalate`, `samples`, `judge`, `agree`, `log`. It returns a `Produced<R>`, which has no public initializer (INV-23). |
| F-HARN-07 | `HarnessRegistry` (lock-guarded). `Squishling.registerHarness(name:)` | Extended | Built-in names cannot be replaced. |
| F-HARN-08 | Only `InvalidOutputError` (and subclasses) and `LLMError` leave a harness | Core | |

### Schema (F-SCHEMA)

| ID | Swift form | Tier | Notes |
|---|---|---|---|
| F-SCHEMA-01 | `String`, `Bool`, `Int` family, `Double`/`Float`/`Decimal`, `[T]`, structs, enums, `Date`, `UUID`, `URL`; constraints via `@Field(...)` | Core (tuples: Extended) | Section 5. A tuple is `SquishTuple<each Element>` (parameter pack), Extended; there is no open `of:` rest (D-5). Standard `format`s (`date-time`, `date`, `uuid`, `uri`) are asserted by the in-house validator. |
| F-SCHEMA-02 | Always strict. There is no `strict` switch | Core | A raw schema that is not strict is a `ConfigurationError` naming JSON paths (INV-01). |
| F-SCHEMA-03 | `T?` becomes `anyOf [T, null]`, key still required | Core | Section 5.2. `T??` is refused. |
| F-SCHEMA-04 | Immutable `struct`; a multi-branch union is an `enum` with associated values | Core | D-4: a union is typed, not a plain hash. Metadata via `Squished<T>`. |
| F-SCHEMA-05 | Two members with one wire name, an empty wire name, or a member named `type` in a union branch is a build error | Core (concept), the Ruby list is Ruby-only | `SQZ0010`/`SQZ0011`. A Swift struct has no method to shadow. |
| F-SCHEMA-06 | The generated reader coerces an integral number (`3.0`, `1e3`) to an `Int` family value and range-checks it | Core | `3.5` is invalid. The in-house parser keeps the number's text, so an `Int64` past 2^53 is exact. |
| F-SCHEMA-07 | `@Field(description: "...")`, and `@SquishResult(description:)` on a type | Core | Sent as guidance, never enforced. |
| F-SCHEMA-08 | `@SquishGiven(...)` and `@SquishDependent(...)` on the result type | Extended | Local-only: removed before the schema reaches an adapter. |
| F-SCHEMA-09 | `@Field(pattern: "...")`, checked at build time (`SQZ0003`) and at schema build | Core | ECMA-262 via an in-house matcher (section 5.8). |
| F-SCHEMA-10 | `RawSchema(json:)` with a `JSONValue`-typed result | Extended | Local `$ref` only, closed keyword set (section 13.3). D-3. |
| F-SCHEMA-11 | See F-VALID-02 | Core | |
| F-SCHEMA-12 | An `enum` with associated values: `anyOf` of strict objects, each with a required `type` property `{"type":"string","enum":["<case>"]}` | Core (typed ports) | Value is the case name in snake_case, or `@Field(wire:)` on the case. The macro injects and strips `type`, requires distinct values, and refuses a branch member named `type` (`SQZ0011`). Section 5.4. |
| F-SCHEMA-13 | The engine wraps a non-object root as `{"value": ...}` and unwraps after validation | Core (ports) | `Bool`, `String`, `[T]`, and union results work. Adapters always get an object root. Paths are reported without `/value`. Section 5.6. |

### Validation (F-VALID)

| ID | Swift form | Tier | Notes |
|---|---|---|---|
| F-VALID-01 | `@SquishValidate func check(_ result: Triage, <inputs by label>) -> Check` | Core | `Check` is `.ok`, a `String` literal, an array literal of strings, or `false` (generic message). May be `async` and `throws`. Runs on schema-valid LLM output only. |
| F-VALID-02 | `@SquishCheck(\Triage.team) func teamExists(_ team: String, ticketText: String) -> Check` | Core | The key path names a top-level property, read by the macro. It runs before `@SquishValidate`. A null optional is skipped. All failures are reported together, prefixed with the wire name. `description:` appends to the field's description. |
| F-VALID-03 | `Check` messages carry `source: .validator`, never `modelDerived` | Core | |
| F-VALID-04 | User code is called directly with no `do`/`catch` wrapper | Core | INV-08. |

### Failures (F-FAIL)

| ID | Swift form | Tier | Notes |
|---|---|---|---|
| F-FAIL-01 | The `SquishlingError` class hierarchy (section 8.1) | Core | |
| F-FAIL-02 | The adapter retries transport failures. The engine moves to the next attempt in a fresh chat | Core | |
| F-FAIL-03 | `RateLimitError` skips the step's remaining attempts. `retryAfter` is a `Duration?` | Core | The engine never sleeps. A sample rethrows at once. A judge skips to its next step. |
| F-FAIL-04 | `ConfigurationError` from the adapter ends the call | Core | Never escalated, never given to `@SquishFallback`. |
| F-FAIL-05 | `RequestRejectedError` with `providerStatus` and `providerCode` (plain tokens only) | Core | An overlong prompt is an `LLMError`. |
| F-FAIL-06 | Empty reply, bad JSON, schema mismatch, failing validator: next attempt, then `InvalidOutputError` | Core | A reply in a code fence is accepted. |
| F-FAIL-07 | `@SquishFallback func f(_ failure: SquishFailure, <inputs>) -> T` | Core | `SquishFailure` is `.invalidOutput(e)` or `.llm(e)`. The return is round-tripped, `isSquished` false. `Handoff` is not a parameter, so no `squish!`. Re-`throw failure.error` to propagate. |
| F-FAIL-08 | Budget checked before each request against the call's own tally | Core | `BudgetExhaustedError`. |
| F-FAIL-09 | Messages carry parse positions and JSON paths, never the response | Core | At most 20 listed. |
| F-FAIL-10 | `InvalidOutputError.errorDetails` with `source` (`.schema`, `.validator`, `.parse`, `.squishling`) | Core | |
| F-FAIL-11 | `cause` is set only by adapters, as a `ProviderFailure` stand-in | Core | `keepCause: true` opts in to the original. |
| F-FAIL-12 | `FinishReason` enum (open to provider values), `isTruncated` | Core | |
| F-FAIL-13 | `DisagreementError.candidates: [any Sendable]` (typed values, boxed) | Extended | |

### Inputs (F-INPUT)

| ID | Swift form | Tier | Notes |
|---|---|---|---|
| F-INPUT-01 | An argument must conform to `SquishInputValue`. `to_squishling` is that conformance | Core | Section 9. A non-conforming type is a **compile error**. Nesting past 100 is `InputRejectedError`. |
| F-INPUT-02 | `PayloadPipeline`: normalize, sanitize, serialize, on the caller's task | Core (normalize, serialize), Extended (sanitize) | |
| F-INPUT-03 | `@SquishSanitize func redact(_ node: JSONValue, path: String, reject: Reject) -> JSONValue`, and `SquishlingConfig.sanitizer` | Extended | Data nodes only, never keys. Config, then policies, then unit, then method. |
| F-INPUT-04 | `SquishImage`, `SquishDocument`, `SquishFile`; `UIImage`/`NSImage` convenience inits | Extended | No duck typing: Swift has no safe equivalent, so files are explicit types. Section 9. |
| F-INPUT-05 | `SquishlingConfig.maxFiles` (20), `maxFileBytes` (20 MB), `maxTotalFileBytes` (100 MB) | Extended | |
| F-INPUT-06 | Only arguments, `@SquishContext` members, `HandoffOptions.context`, and generated source constants leave | Core | |

### Observability (F-OBS)

| ID | Swift form | Tier | Notes |
|---|---|---|---|
| F-OBS-01 | `@Squawk(on: [.rejections, .final]) func report(_ report: SquawkReport) async throws`; `SquishlingConfig.squawk` | Core | Runs inline on the caller's task. Its errors propagate. |
| F-OBS-02 | `SquawkOn: OptionSet` (`.all`, `.rejections`, `.retries`, `.final`) | Core | Resolves independently of the hook. |
| F-OBS-03 | One final report for a budget or disagreement stop | Core | INV-13. |
| F-OBS-04 | `CallID` (UUID). `Squishling.withCallID("id") { handle in ... }`. `callID: .input("orderId")` | Core (generated), Extended (supplied) | Task-local, claimed by the first squished call in the block. |
| F-OBS-05 | `protocol OuterLoopAgent` plus optional sub-protocols | Extended | Section 10.3. |
| F-OBS-06 | `protocol SquishLogger`; `os.Logger` bridge in core, swift-log bridge optional | Core | Section 10.1. |
| F-OBS-07 | `Usage` struct | Core | `cacheReadTokens`, `cacheWriteTokens`, `thinkingTokens` are optional. |

### Apprentice, experiments, adapters, config, testing, verification

| ID | Swift form | Tier | Notes |
|---|---|---|---|
| F-APPR-01 | `apprentice: .init(when:, goal:, ...)` plus `@ApprenticeCompare`/`@ApprenticeKey`/`@ApprenticeReport` hook methods | Extended | Section 10.4. |
| F-APPR-02 | `ApprenticeOutcome` enum | Extended | |
| F-APPR-03 | `ApprenticeRunner.inline` / `.background(maxQueue:)` / a closure; `await Apprentice.drain()` | Extended | Inputs are `Sendable` values, so the copy a background runner needs is free (value semantics). |
| F-APPR-04 | `Squishling.recordOutcome(chosen:requestID:apprentice:person:)` | Extended | |
| F-EXP-01 | `Experiment.on(Unit.self, .method)` with a builder | Extended | One challenger. Exclusive with apprentice (`SQZ0014`). |
| F-EXP-02 | `ExperimentAssignment`: SHA-256 of `"<key>\n<unit>"`, first 4 bytes big-endian, mod 10,000 | Extended | In-house SHA-256 (section 13.2). Callable fingerprints are port-local. |
| F-EXP-03 | Challenger members of the builder | Extended | No members for fields, validators, fallback, predicate, or sanitizers. |
| F-EXP-04 | Revert on `InvalidOutputError`, `LLMError`, `revertOn:`, a refused transformed input | Extended | |
| F-EXP-05 | `window`, `experimentEnded`, `experimentRunning`, `SquishlingConfig.experimentsEnabled` | Extended | |
| F-ADAPT-01 | `protocol SquishAdapter: Sendable` (section 11.1) | Core | `captureContext`/`withContext` are dropped: task-locals flow into child tasks (D-12). |
| F-ADAPT-02 | `SquishAdapter.httpFailure(status:retryAfter:)` and `contextLength(_:)` | Core | The reference's status mapping. |
| F-ADAPT-03 | `AdapterRegistry.register(name, factory)` | Core | One registry for built-in and custom adapters. |
| F-ADAPT-04 | `adapter: .candidates([...])` | Extended | First registered, available adapter wins. |
| F-ADAPT-05 | `SQUISHLING_ADAPTER` read at resolution via `ProcessInfo` | Extended | Never at load. |
| F-ADAPT-06 | `Secret` (section 10.5) | Core | |
| F-ADAPT-07 | `OpenAICompatibleAdapter` in `SquishlingCore`, on `URLSession` only | Core | In core: it adds no dependency (guide section 7). |
| F-ADAPT-08 | `SquishlingFoundationModels`: Apple's on-device model | Core (one per language) | Section 13.4. |
| F-CONF-01 | `Squishling.configure { }`, `Squishling.config`, `SquishlingConfig` | Core (basic), Extended (rest) | Value type, frozen into a snapshot per call. `resetConfig()` is test-only. |
| F-CONF-02 | `apprenticeEnabled`, `experimentsEnabled` | Extended | |
| F-TEST-01 | `ScriptedAdapter` in `SquishlingTesting` | Core | A real adapter. Section 11. |
| F-TEST-02 | `.fail(.serverError / .overloaded / .timeout / .contextLength / .rateLimit(retryAfter:) / .badRequest / .unauthorized / .forbidden)` | Core | |
| F-TEST-03 | `adapter.requests`, `.conversations`, `.requests(matching:)` | Core | |
| F-TEST-04 | `assertNoLLMCall`, `assertLLMCalls(_:)`, `forbidProviderCalls()` | Core | Throw `SquishTestFailure`, never a `SquishlingError`. |
| F-TEST-05 | `Squishling.stubResult(_:)`, `Squishling.stubError(_:)` | Core | The value is built through the schema. |
| F-TEST-06 | `unit.squishPreview(_:)`, `squishValidate`, `squishFallback(for:)`, `validReply(for:)`, `invalidReply(for:)` | Core | |
| F-TEST-07 | `withApprentice`, `captureApprentice`, `withChallenger`, `withChampion`, `step(arm:)` | Extended | |
| F-VERIFY-01 | `Squishling.verify(units:)` / `verifyOrThrow(units:)`, plus macro diagnostics (section 12) | Core | |
| F-VERIFY-02 | `SquishlingVerify` product (`SquishVerifyCommand`), a `swift test` check, and `Verify.assertValid` | Core (the concept) | Section 12. |
| F-CONC-01 | `@TaskLocal` routing state. Callbacks on the calling task. Only adapter requests overlap | Core (rule), Extended (samples) | Section 8.4. |

## 5. Schema and typed results

The result type is the single source of the strict schema (P4). `@SquishResult` generates, per type, a conformance to:

```swift
public protocol SquishInputValue: Sendable {
    func squishValue() -> JSONValue  // plain data going out (INV-16)
}

public protocol SquishSchemaType: SquishInputValue {
    static func squishSchema(into builder: inout SchemaBuilder) -> SchemaNode  // the strict schema
    init(squishing json: JSONValue) throws  // reader: input is already schema-valid
    func squishJSON() -> JSONValue  // writer: explicit nulls, wire names, declared order
}
```

Built-in types conform in `SquishlingCore`. A struct's macro emits one line per stored property
(`.property("priority", Priority.squishSchema(into: &builder))`), and the compiler resolves each type. There is no reflection, no
`Mirror`, and no dependence on synthesized `Codable`. The reader is generated rather than `JSONDecoder` because Codable
synthesis **omits** a nil optional on encode (strict mode needs an explicit `null`), applies a key strategy and a
default-values policy of its own, and its errors can echo input text (INV-09). A type may also be `Codable` for the app; the
two are independent (open question Q-8).

### 5.1 Type mapping

| Swift type | JSON Schema | Notes |
|---|---|---|
| `String` | `{"type":"string"}` | |
| `Bool` | `boolean` | |
| `Int`, `Int8`...`Int64`, `UInt`...`UInt64` | `integer` | F-SCHEMA-06 coercion, range-checked on read. |
| `Double`, `Float`, `Decimal` | `number` | `Decimal` is read from the number's text, so it keeps precision. NaN and infinity are not JSON and are refused on write. |
| `enum E: String` (no associated values) | `{"type":"string","enum":[...]}` | Values are the raw values, else the snake_cased case names. Non-`String` raw types are refused. |
| `Date` | `string`, `format: date-time` | RFC 3339 only. The validator asserts the format. |
| `UUID`, `URL` | `string`, `format: uuid` / `uri` | |
| `[T]`, `ContiguousArray<T>` | `array` with `items` | |
| `T?` | `anyOf [T, {"type":"null"}]` | Key still required. |
| `struct` marked `@SquishResult` | `object` | Every stored property required, `additionalProperties: false`. |
| `enum` with associated values marked `@SquishResult` | `anyOf` of branch objects | Section 5.4. |
| `SquishTuple<each E>` | `array` with `prefixItems`, `items: false` | Extended. |

**Refused (build error `SQZ0002`; `ConfigurationError` from the builder).** Each is something the type system can express
that INV-01 forbids or a strict-mode provider cannot take. Most are refused simply because the type has no
`SquishSchemaType` conformance, so the compiler says so; the rest are macro diagnostics:

- `Dictionary`, `Any`, `AnyHashable`, `[String: Any]`, `Encodable` existentials, `JSONValue` members: an open map has no closed `properties`. Use an array of key/value structs. (A `JSONValue` result is the raw-schema path only, F-SCHEMA-10.)
- `Set<T>`: no `uniqueItems` in strict mode. Use an array. (As an *input*, a set is sent as an array, section 9.)
- `T??`, tuples (outside `SquishTuple`), `Character`, `Data`, `Void`, closures, `Int128`, and non-`String` raw-value enums.
- A `class` or `actor` result: results are value types, so `@SquishResult` on a class is refused.
- Property wrappers on a result's properties, and `@Field` constraints that don't fit the type (`minLength` on an `Int`).
- Two properties with one wire name (`SQZ0010`).

Computed properties, `static` members, and stored `let` properties with an initial value are not part of the schema. A stored
`var` with a default value is a schema property that stays **required** (the default does not make it optional); `SQZ0015` warns.

### 5.2 Nullability and optionality

```swift
@SquishResult
struct Triage {
    var priority: Priority
    var team: String
    var note: String?
}
```

```json
{
  "type": "object",
  "properties": {
    "priority": { "type": "string", "enum": ["low", "medium", "high"] },
    "team": { "type": "string" },
    "note": { "anyOf": [{ "type": "string" }, { "type": "null" }] }
  },
  "required": ["priority", "team", "note"],
  "additionalProperties": false
}
```

`String?` makes the key required with a nullable value. A non-optional `String` cannot be `null`: the schema check rejects the
reply before the reader runs. A reply that **omits** `note` is invalid (strict mode forbids it), even though a
synthesized `Decodable` would accept it, which is another reason the engine validates first and reads second.

### 5.3 Nesting, arrays, recursion

Nested `@SquishResult` structs become inline objects, or `$ref` into `$defs` when a type is used more than once or is
recursive. Every `$defs` target is strict. `SchemaBuilder` carries a `visiting` set keyed by the macro-emitted type name, so
mutual recursion terminates.

```swift
@SquishResult
struct Category {
    var name: String
    var children: [Category]  // recursive through an array
}

@SquishResult
indirect enum Expr {
    case number(value: Double)
    case sum(left: Expr, right: Expr)
}
```

A struct cannot contain itself directly in Swift (infinite size), so recursion goes through arrays or `indirect` enums, which
is exactly what the schema walker handles. The reader is recursive with a depth guard of 100; a deeper reply is invalid output
at a path. `SQZ0016` warns on a recursive type with no terminating path (an empty array, a nullable, a non-recursive case).

### 5.4 Unions (F-SCHEMA-12)

An enum with associated values is Swift's native tagged union, and the port types it:

```swift
@SquishResult
enum TicketAction {
    case refund(amount: Decimal)
    case escalate(team: String, reason: String?)
    case close  // an object with only `type`
}
```

Schema: `anyOf` of three strict objects. Each branch has the required property
`"type": {"type":"string","enum":["refund"]}` (a one-value enum, which providers take where `const` is patchy), then the
case's labels as properties (`amount`; `team`, `reason`). The value is the case name in snake_case, or `@Field(wire:)`
on the case. A case with one unlabeled payload that is itself a `@SquishResult` struct is flattened: that struct's
properties plus `type`. The macro injects `type` when writing, selects the branch by `type` when reading, requires distinct
values, and refuses a branch with its own `type` property (`SQZ0011`, with the fix: rename that member's wire name). A union of scalars
or of one object and `null` needs no discriminator (`String?` is just `T?`). A union cannot be the root of the provider
request, which section 5.6 handles.

### 5.5 Descriptions and constraints

| Swift | Schema |
|---|---|
| `@Field(description: "...")` | `description` (property). `@SquishResult(description:)` on a type or enum |
| `@Field(minLength: 1, maxLength: 80)` | `minLength`/`maxLength` on strings |
| `@Field(minItems: 1, maxItems: 10)` | `minItems`/`maxItems` on arrays |
| `@Field(minimum: 1, maximum: 5)` | `minimum`/`maximum` on numbers |
| `@Field(pattern: "^[A-Z]{2}-[0-9]+$")` | `pattern` (ECMA-262, section 5.8) |

One attribute (`@Field`) carries every property-level setting, including `wire:`. Per-field guidance belongs in
`description:`, not in the purpose. `@Field` on an enum case takes `wire:` and `description:`.

### 5.6 Roots and raw schemas

| Declared return | Meaning |
|---|---|
| a `@SquishResult` struct | The object-root form. Core. |
| `Bool`, `String`, `Int`, `[T]`, or an enum union | **F-SCHEMA-13.** The engine, never an adapter, sends `{"type":"object","properties":{"value":<declared schema>},"required":["value"],"additionalProperties":false}`, validates the reply, and unwraps `value` before reading. The declared schema is held to INV-01 like any other. Paths are reported against the declared schema (no `/value` prefix). Adapters always receive an object root. |
| `JSONValue` with `RawSchema(json:)` | Extended: the raw-schema path. The schema is checked by `SchemaStrictness` and refused with paths if not strict. |

### 5.7 Wire-name policy (P11)

1. `@Field(wire: "name")` on a property or enum case wins. For a method's argument names, `@Squish(..., wire: ["ticketText": "ticket_txt"])`. For context, `@SquishContext(wire:)`.
2. A `String`-raw-valued enum uses its raw values.
3. Otherwise the identifier is converted to `snake_case`: lower-case with `_` inserted at lower-or-digit to upper and upper-upper to lower boundaries. `ticketText` becomes `ticket_text`, `httpStatus` becomes `http_status`, `ticketID` becomes `ticket_id`, `line1Text` becomes `line1_text`, and a case `needsReview` becomes `needs_review`.

The same policy names `arguments` keys, `context` keys, enum values, and discriminator values. The macro writes the final
names into the schema, the reader, and the writer, and rejects two members with one wire name. Enum values and free-form
keys are never converted. `JSONEncoder.keyEncodingStrategy` is never consulted: the core does not use `JSONEncoder`.
`Squishling.printWire(for: TicketTriager.self)` (and `swift run verify --print-wire`) shows the mapping.

### 5.8 `pattern` is ECMA-262, not ICU

`NSRegularExpression` is ICU: `$` also matches before a trailing newline, `\d`, `\w`, and `\b` are Unicode-aware, `.` excludes
`\u0085`, and there is no time limit. Swift's `Regex` is Unicode-aware by default and also backtracks. Neither is ECMA-262, and
neither is safe to run on model-controlled text. So the port has its own matcher (`EcmaPattern`), used by the macro (build
time) and the schema builder (runtime):

1. **Parse** the pattern as ECMA-262 in Unicode (`u`) mode, restricted to a regular subset: literals, `.`, classes, `\d\w\s\D\W\S\b\B`, `\uXXXX`, `\u{...}`, `\xXX`, groups (capturing and `(?:)`), alternation, `* + ? {n,m}` (lazy forms are accepted, and irrelevant to match or no match), `^`, `$`. Anything else (lookaround, backreferences, named groups, `\p{}`, flags) is refused with the schema path: `SQZ0003` at build time, `ConfigurationError` at runtime. Counted repetition is capped (`{n,m}` up to 1000, 50,000 NFA states).
2. **Compile** to an NFA and run it with a Pike simulation over Unicode scalars. Matching is linear in the text, so a model's output cannot cause catastrophic backtracking. `^` and `$` anchor the whole string (no `m` flag), `.` excludes `\n \r \u2028 \u2029`, and `\d \w \s` are ECMA's sets.

This is about 300 lines with no dependency, it gives exact semantics on Apple platforms, Linux, and Windows, and it
removes the open worry of the Python port (a pathological pattern on model text). The whole-string rule has a conformance
case with a trailing `\n` (INV-05).

### 5.9 One result type from both paths (INV-04)

```text
LLM reply text -> JSONValue -> schema validate -> T(squishing:) -> field checks -> @SquishValidate -> T
@SquishImpl / @SquishFallback T -> t.squishJSON() -> schema validate -> T(squishing:) -> T        (no @SquishValidate)
```

A deterministic value is written with the same generated writer, validated against the same schema, and re-read as a **fresh**
`T`. A hand-built struct that breaks `minLength`, a pattern, a range, or a `Double.nan` is caught, and the typed signature
cannot make the validation unreachable. The cost is one small serialize per deterministic call; it is the price of INV-04.

### 5.10 `squished?` as a sibling (P12)

For every `@Squish func x(...) async throws -> T` the macro also emits `func xDetailed(...) async throws -> Squished<T>`. `x`
is `try await xDetailed(...).value`.

```swift
public struct Squished<T: Sendable>: Sendable {
    public let value: T
    public let isSquished: Bool  // false for @SquishImpl and @SquishFallback
    public let callID: String
    public let requestID: String?
    public let usage: Usage?
    public let model: String?
    public let provider: String?
    public let models: [String]
}
```

`requestID` names the request that answered, and is `nil` for a deterministic return. A name that collides with a member is
a compile error (`SQZ0012`).

## 6. Routing and handoff

**Order of a call** (all on the caller's task):

1. Resolve the Definition (the overlay is precomputed per method at first use).
2. `@SquishWhen`: `true` means the LLM. It receives the raw inputs, before any sanitizer.
3. Otherwise run `@SquishImpl` if present. No `@SquishImpl` means the LLM.
4. Round-trip the return (5.9), or run the LLM path: build the payload, run the harness, validate.
5. On `InvalidOutputError` or `LLMError` from the LLM path, run `@SquishFallback` if declared.

**Parameter binding.** Hooks name the inputs they want as parameters, matched to the `@Squish` method's labels, any subset, any
order. Reserved parameters are filled by the engine: the typed result (an unlabeled first parameter, in validators and
checks), `Handoff<R>` (in `@SquishImpl` only), and `SquishFailure` (in the fallback). The macro matches **names**
syntactically and emits a typed call in a thunk; **types are matched by the compiler** at that call, so a mismatch is an
ordinary type error at the hook (`SQZ0009` covers the name-level mistakes). There is no keyword introspection at runtime. The generated
`TriageInputs` struct is public for tests and the builder.

**No implementation (F-ROUTE-02).** A unit with no `@SquishImpl` has an LLM-only body. A `@SquishWhen` with no `@SquishImpl` is
`SQZ0017` (nothing to fall to).

**Handoff.**

```swift
public final class Handoff<R: SquishSchemaType>: Sendable {
    public func squish(_ options: HandoffOptions = .init()) async throws -> R
}

public struct HandoffOptions: Sendable {
    public var purpose: String?
    public var appendToPurpose: [String] = []
    public var context: [String: any SquishInputValue] = [:]  // plain data only, INV-16
    public var model: ModelChoice?  // .model("m") or .escalation([...]); replaces, never merges
    public var provider: String?
    public var params: Params?  // merges key by key
    public var cache: CacheSetting?
    public var harness: Harness?
    public var maxTotalOutputTokens: Budget.Limit?
    public var maxTotalInputTokens: Budget.Limit?
}
```

The type has no schema, predicate, fallback, validator, or sanitizer member (F-LAYER-05). A `Handoff` is created per
call and valid only while `@SquishImpl` runs: after it returns, `squish` throws `ConfigurationError`. It is a parameter of no
other hook, so it cannot be called from a fallback (F-ROUTE-03). Passing it to a helper works ("anywhere beneath"). Whether to make it `~Escapable`
for a compile-time guarantee once that is stable is open question Q-10.

**Declared rescue.** `@SquishRescue(ParseError.self, as: "parse_error")` makes the generated wrapper catch that type from
`@SquishImpl` and hand off with the error as context (class and message). It is active only while the implementation runs, the
first match wins (subclass declarations first), and a `SquishlingError`, a `CancellationError`, and a `Testing` error are never rescued (INV-23).

## 7. Escalation, harness, params and cache

### 7.1 Steps

```swift
public struct Step: Sendable, ExpressibleByStringLiteral {
    public var model: String
    public var attempts: Int = 1
    public var priority: Int?
    public var rotate: Bool = true
    public var provider: String?
    public var adapter: String?
    public var params: Params?
    public var cache: CacheSetting?
    public var forwardRejected: Bool = true
    public var retryTemperature: Double?
    public var includeWhen: HookReference?  // a @SquishIncludeWhen method's name

    // swiftlint:disable:next function_parameter_count -- one initializer carries every Step option (F-MODEL-02 to -11)
    public init(
        _ model: String,
        attempts: Int = 1,
        priority: Int? = nil,
        rotate: Bool = true,
        provider: String? = nil,
        adapter: String? = nil,
        params: Params? = nil,
        cache: CacheSetting? = nil,
        forwardRejected: Bool = true,
        retryTemperature: Double? = nil,
        includeWhen: HookReference? = nil
    )

    public init(stringLiteral model: String) {
        self.init(model)
    }
}
```

Macro arguments are type-checked against the macro's declaration and then embedded verbatim, so every argument is a real Swift
expression with autocomplete. That is why the policy needs no constants-only restriction.

### 7.2 Resolution

`SquishPolicy.overlay(parent, child)` is one pure function over `SquishDefinition`. Levels, most specific first: handoff options
or `@SquishRescue` arguments, `@Squish` arguments, `@Squishling` arguments, then `policies:` (last listed first), `Squishling.configure`,
and the adapter's default model. Model and escalation replace; harness and cache replace; params merge by key (`nil` unsets);
budgets merge limit by limit; `squawk` and `squawkOn` resolve independently; sanitizers all run.

### 7.3 Harness options as values

```swift
public enum Harness: Sendable {
    case escalation
    case squishsum(compare: HookReference? = nil)
    case judgedSquishsum(
        judge: Step? = nil,
        kind: JudgeKind = .chat,
        minConfidence: Double = 0.8,
        instructions: String? = nil,
        compare: HookReference? = nil
    )
    case custom(name: String, options: JSONValue = .null)  // a registered harness; options validated at declaration
}
```

`harness: .judgedSquishsum(judge: Step("claude-opus-4-5"), compare: "sameTeam")` is the declaration form.

### 7.4 Params, cache, budgets

- `params: ["temperature": 0]` (`Params: ExpressibleByDictionaryLiteral`, values `ParamValue`). Reserved keys (`model`, `messages`, `tools`, `stream`, `response_format`, `cache_control`, and the structured-output keys) are `SQZ0005` for literal keys and refused at runtime for dynamic ones (INV-18).
- `cache: .system` is the default (`SquishlingConfig.defaultCache`). `.request` and `.off` are explicit. `scope` is Squishling's key and never reaches a provider.
- `maxTotalOutputTokens:`/`maxTotalInputTokens:` on `@Squishling`, `@Squish`, or `HandoffOptions`. `.unlimited` lifts an inherited limit.

### 7.5 The builder (the macro-free front end)

The same Definition, for dynamic cases (units built from configuration), for library code, and for projects that do not allow
macros. It lives in `SquishlingCore`, and it is what the conformance suite uses:

```swift
let triage = SquishMethod<TriageInputs, Triage>("TicketTriager#triage") {
    Purpose("Assign a priority and a team to a support ticket.")
    Escalation {
        Step("claude-haiku-4-5", attempts: 2)
        Step("claude-sonnet-5-5")
    }
    Params(["temperature": 0])
    MaxTotalOutputTokens(25_000)
    Context("customer_tier", tier)
    When { inputs in !routine.contains(inputs.ticketText) }
    Implementation { _ in Triage(priority: .low, team: "support", note: nil) }
    Validate { result, _ in tier == "enterprise" && result.priority == .low ? "enterprise tickets are never low" : .ok }
    Fallback { _, _ in Triage(priority: .medium, team: "support", note: nil) }
}
let result = try await triage(TriageInputs(ticketText: text))
```

It is a result builder, which is how Swift reads declarative configuration. `TriageInputs` and `Triage` conform to
`SquishInputs` and `SquishSchemaType` by hand (a few lines each) or with `@SquishResult`/`@SquishData`. The builder adds no
semantics the macros lack, and it needs no swift-syntax.

## 8. Errors and async/cancellation

### 8.1 The error hierarchy

```text
SquishlingError : Error, Sendable
├── ConfigurationError            never retried, escalated, or given to a fallback
│   ├── RequestRejectedError      providerStatus, providerCode
│   ├── VerificationError         report, problems
│   └── MissingAdapterPackageError   (an adapter's package or framework is absent)
├── InputRejectedError            rejections: [InputRejection(path:, message:)]
├── InvalidOutputError            errors, errorDetails, raw, attempts, models, finishReason, isTruncated
│   ├── DisagreementError         candidates, verdict, reason
│   └── BudgetExhaustedError      limit, max, used
└── LLMError                      cause set only by adapters
    └── RateLimitError            retryAfter: Duration?
```

**Decision: a sealed class hierarchy** (`public class`, not `open`, so only this module subclasses it), with every property an
immutable `let` so the classes are `Sendable`. Why not an enum or protocols? The taxonomy is a tree whose branches carry payloads,
and the engine's rule is "match a family": `catch let e as ConfigurationError` is INV-24's single filter and matches
`RequestRejectedError` and `VerificationError` exactly as the reference's inheritance does. An enum would need a nested
pattern per family, and protocols would duplicate payloads. For exhaustive `switch`, each error has `kind` (`.configuration`,
`.inputRejected`, `.invalidOutput`, `.llm`), and the fallback receives the typed `SquishFailure` enum.

```swift
public enum SquishFailure: Sendable {
    case invalidOutput(InvalidOutputError)  // DisagreementError and BudgetExhaustedError included
    case llm(LLMError)  // RateLimitError included

    public var error: SquishlingError {
        switch self {
        case .invalidOutput(let error): return error
        case .llm(let error): return error
        }
    }
}
```

`raw` is a `ModelOutput` (section 10.5) so error trackers and `dump(error)` cannot print it, and every class has an empty
`customMirror`. The user's own errors are never caught and wrapped: hooks are called directly, and the engine rethrows with a bare
`throw`. Test-support errors (`UnscriptedRequestError`, `ProviderCallError`, `SquishTestFailure`) conform to `Error` directly
(INV-25).

### 8.2 async, cancellation, timeouts

- Every entry point is `async throws`. `@SquishImpl`, hooks, and validators may be sync or `async`, and may `throw`.
- A call is cancelled with `Task.cancel()` (or by the structured scope around it). Cancellation reaches every `adapter.complete`
  (`withTaskCancellationHandler` cancels the `URLSessionDataTask`), the sample requests, and every `await` in the orchestrator, which calls
  `try Task.checkCancellation()` at attempt boundaries.
- A cancelled call throws `CancellationError` **unwrapped**. It is never retried, never escalated, never given to `@SquishFallback`,
  and never rescued by `@SquishRescue`. An adapter maps `URLError.cancelled` to `CancellationError` when `Task.isCancelled`, and a
  transport timeout (`URLError.timedOut`) to `LLMError`.
- **Consistency on cancel.** Budget tallies and the conversation are per call and die with it. Rotation counters advance when a
  call *starts*, synchronously, under a lock, and are never rolled back. Squishling's budget never cuts a request short
  (INV-07); a caller's cancellation is the caller's choice and is passed to the adapter.
- The stdlib has no structured timeout. Use a task-group race, `swift-async-algorithms`, or the adapter's `totalTimeout`; a
  timeout the caller imposes by cancelling is a `CancellationError`, not an `LLMError`.

### 8.3 Routing state: `TaskLocal`

`@TaskLocal static var frame: RoutingFrame?` holds `{ unit, method, phase (.predicate, .implementation, .fallback, .purpose, .llm), level }`.
It flows across `await` and into child tasks (`async let`, task groups), but **not** into `Task.detached`, and the engine never uses `detached`.
A call that arrives while the frame is for the same unit and method in the `.predicate`, `.fallback`, or `.purpose` phase is **nested**
and runs the implementation directly. `super.triage(...)` from an override (Extended) reaches a base level that differs from the frame's, so it is
one call. A recursive call re-enters the most-derived level and is routed independently (F-ROUTE-05). `Squishling.withRuntime`,
`withCallID`, and `Testing` scopes are the same mechanism.

### 8.4 Callbacks and concurrency (INV-21)

- The orchestrator is an `async` function that takes `isolation: isolated (any Actor)? = #isolation` (SE-0420), so it runs in the caller's
  isolation. Every callback (`@SquishWhen`, `@SquishValidate`, `@SquishFallback`, compare, include-when, squawk, outer-loop
  hooks) runs on the **calling task**, one at a time, never inside a sample child task. A `@MainActor` view model that calls a unit gets hooks
  on the main actor when the hook is `@MainActor` or `nonisolated` sync; Swift 6.2's `nonisolated(nonsending)` default makes
  this the norm (open question Q-4).
- **Only adapter requests overlap.** `squishsum` starts two requests with `async let a = adapter.complete(...)` and
  `async let b = ...`, and `judgedSquishsum`'s judge is sequenced after them; a custom harness's `samples(n)` uses a
  `withThrowingTaskGroup`. The child tasks run **only** `adapter.complete` and return a `Sendable` response. Parsing, validation, token
  tallies, and every callback happen afterwards on the parent, in sample order. So the tally needs no lock (D-13: a failing sample cancels
  its sibling request, as structured concurrency does; a budget never does).
- `TaskLocal` values flow into those child tasks, so an adapter sees the call id, the runtime scope, and any `os_signpost` or OpenTelemetry
  context without `capture_context`.
- **Sendable.** `SquishUnit`, `SquishSchemaType`, `SquishInputValue`, `SquishAdapter`, `Step`, `SquishDefinition`, and every error are `Sendable`.
  Shared mutable state (rotation counters, the harness and adapter registries, the apprentice drain set) lives in small lock-guarded
  boxes (`NSLock`; `Synchronization.Mutex` once the floor passes macOS 15 and iOS 18). It is never an actor: an actor hop on the call path would add a
  suspension point and a place for cancellation to land mid-update. `SquishRuntime` is a `final class: Sendable`.
- `SquishRun` primitives throw `ConfigurationError` when called from a task that is not the call's own (checked by task identity
  with `withUnsafeCurrentTask`), so a harness that spawns its own children cannot call them there.

## 9. Inputs and files

**Plain data (F-INPUT-01, INV-16).** An argument or context value must conform to `SquishInputValue`. Provided in core:
`String`, `Bool`, the integer and floating types, `Decimal`, `Date`, `UUID`, `URL`, `Optional`, `Array`, `Set` (sent as an array),
`Dictionary<String, V>` with plain `V` (as an input, a map is fine), `SquishImage`, `SquishDocument`, `ErrorContext` (an error's class and
message only), and `JSONValue`. Your own types opt in explicitly: `@SquishData` generates the conformance from the stored
properties (the opt-in), or `extension Ticket: SquishInputValue { func squishValue() -> JSONValue }` is the hand-written hook
(`to_squishling`). **A type that does not conform does not compile**, so an `NSManagedObject`, a `ModelContext`, a SwiftData `@Model`, or a class holding
credentials can't be sent by accident. `Any` and `AnyObject` have no conformance. Nesting past 100 levels is an `InputRejectedError`.

**Pipeline (INV-14).** `PayloadPipeline.build` runs on the caller's task in the generated wrapper (and in an apprentice's `prepare`,
before a background hand-off). It normalizes `{ arguments, context }` into `JSONValue`, runs sanitizers, then serializes. Every refusal is one
`InputRejectedError` listing `InputRejection(path:, message:)`. String keys are masked as `[key]`, only the author's own member names are quoted, and values, bytes,
file names, and URLs never appear. JSON objects are written in declared order.

**Sanitizers (Extended).** `@SquishSanitize func redact(_ node: JSONValue, path: String, reject: Reject) -> JSONValue`. Offered each data node, parents first. The return value
replaces the node, and `reject("message")` records a problem. All levels run, and no argument or `Handoff` switches one off.

**Files (Extended).**

| Input | Form |
|---|---|
| `SquishImage(data:mediaType:)`, `SquishImage(contentsOf: URL)`, `SquishImage(url:mediaType:)`, `SquishImage(uiImage:)` / `(nsImage:)` | image part. A signature check confirms the type. A remote URL is never downloaded. |
| `SquishDocument(data:)`, `(contentsOf:)` | a PDF |
| `SquishFile(data:)`, `(contentsOf:)` | sniffed by signature (PNG, JPEG, GIF, WebP, PDF), else refused. Text is never read as a file. |

Swift has no safe duck typing and reflection is banned, so files are explicit types; a `PhotosPickerItem` or a Vapor `File` is
converted with one line (the Vapor package adds `File.asSquishFile()`). Files serialize as `{"attached_image": N}` / `{"attached_document": N}`
placeholders (numbered per kind, deduplicated by SHA-256 of the content) plus content parts for adapters that declare `supportsImages` and
`mediaTypes`. `SquishImage` and `SquishDocument` are structs over a private storage class, with `description`, `debugDescription`, and `customMirror`
that print "image/png, 1234 bytes" (no bytes, no URL query), an `Encodable` conformance that writes only that description, and no `Decodable`
(INV-15). Limits come from `SquishlingConfig`. Sizes are checked before reading where known (`URLResourceValues.fileSize`), and a stream read stops
one byte past the limit.

## 10. Observability

### 10.1 Logging

`SquishLogger` is the core's sink: `isEnabled(_:)` and `log(_ level:, _ event: StaticString, fields: [String: String])`, no-op by default. Messages are
static, and fields are labels, steps, attempts, paths, and positions, never a response (INV-09, INV-27). Two bridges:

- **`os.Logger`** (Apple platforms): `OSLogSquishLogger`, in core behind `#if canImport(os)`, because it costs no dependency. Field values are interpolated with
  `privacy: .public` only for labels and model names; everything else keeps the default (private).
- **swift-log** (server-side Swift): `SquishlingSwiftLog`, an optional package that maps to a `swift-log` `Logger` with `call_id` and `label` metadata.

### 10.2 Squawk

```swift
// The report carries output (a ModelOutput?), error (a SquishlingError?), and metadata.
@Squawk(on: [.rejections, .final])
func report(_ report: SquawkReport) async throws
```

`SquawkMetadata` holds `label`, `attempt`, `attempts`, `final`, `repeated`, `model`, `provider`, `params`, `input` (the sanitized payload), `usage`,
`finishReason`, `role`, `sample`, `stopped`, `callID`, `requestID`, `apprentice`, and the experiment tags. It resolves per setting (method, unit, config).
It runs inline on the caller's task after each attempt, and its errors propagate. The final report for a budget or
disagreement stop is sent once (INV-13) by the invoker, for built-in and custom harnesses alike. `output` is a `ModelOutput`.

### 10.3 Outer-loop agents

```swift
public protocol OuterLoopAgent: Sendable {
    /// Wraps one provider request. `proceed` returns usage only: never input or output (INV-22).
    func around(_ call: OuterLoopCall, _ proceed: () async throws -> Usage) async throws
}

public protocol OuterLoopReporting: OuterLoopAgent {
    func report(_ report: SquawkReport) async throws  // the only output channel
}

public protocol InvalidOutputObserving: OuterLoopAgent {
    func invalidOutput(_ rejection: Rejection) async throws
}

public protocol ApprenticeObserving: OuterLoopAgent {
    func apprentice(_ review: ApprenticeReview) async throws
}

public protocol OutcomeObserving: OuterLoopAgent {
    func outcome(_ outcome: Outcome) async throws
}

public protocol ExperimentObserving: OuterLoopAgent {
    func exposure(_ exposure: Exposure) async throws
    func ended(_ ending: ExperimentEnd) async throws
}

public protocol ExperimentGating: OuterLoopAgent {
    func isRunning(key: String, fingerprint: String) -> Bool?
}
```

F-OBS-05's "called only when defined" is Swift's conformance test: the runtime calls a hook only if the agent conforms (`agent as? any OuterLoopReporting`).
`OuterLoopCall` holds label, purpose, harness, `handedOff`, role/sample, attempt/attempts, model/provider, request type, `callID`, `requestID`, `adapter`, and experiment tags, never
input or output. A Coolhand agent is an optional package if and when a Swift Coolhand client exists (open question Q-11).

### 10.4 Tracing, signposts, and the other hooks

Swift has no in-box tracing API like .NET's `ActivitySource`, so:

- **Apple platforms, in core:** `OSSignposter` intervals for `squishling.call` and `squishling.request` (`SquishlingConfig.signposts`, off by default), with the label, model, and attempt as the only metadata. They show in Instruments with no package.
- **OpenTelemetry-Swift, optional (`SquishlingOpenTelemetry`):** an outer-loop agent that opens a span per request with GenAI semantic-convention attributes (model, provider, token usage, `squishling.call_id`, `squishling.request_id`, step, role). It records **no prompt, input, or output** by default, since an exporter is another place data leaves (INV-09). Spans nest under the caller's active span, which flows by task-local.

**Apprentice and experiments (Extended).**

```swift
// Inside TicketTriager's primary declaration.
@Squish(
    "Assign a priority and a team to a support ticket.",
    apprentice: .init(goal: "Replace routing rules", when: .samplePercent(10))
)
func triage(ticketText: String) async throws -> Triage

@ApprenticeCompare
func sameTeam(_ ruby: Triage, _ llm: Triage) -> Bool {
    ruby.team == llm.team
}

extension TicketTriager {
    static let cheaperModel = Experiment.on(TicketTriager.self, .triage)
        .goal("Cut cost without losing accuracy")
        .hypothesis(.lowers("cost"), .holds("accuracy"))
        .window(starts: startDate, ends: endDate)
        .splitBy { (inputs: TriageInputs) in inputs.ticketText }
        .challenger(trafficPercent: 10) { $0.escalation([Step("claude-haiku-4-5")]).revertOn(TimeoutError.self) }
}
```

The generated `Methods` enum (`.triage`) gives a typed method reference, since Swift cannot form a key path to a method. Apprentice mode
always returns the implementation's result: the shadow run is an unstructured `Task` started after the caller's value exists, runs through the `Invoker` (never `squish_fallback`),
and any error, the developer's `when`/`compare`/`key` included, goes to the report hook's `error` and `SquishLogger`, never the caller (INV-10).
Inputs are `Sendable` value types, so a background runner gets true copies without a deep-copy pass; class-typed state on the unit is shared live, as in Ruby. The task
resets the routing frame to `.llm`. Experiment assignment is the reference's SHA-256 bucket (deterministic, stateless), and the challenger builder has no members for fields,
validators, the fallback, the predicate, or sanitizers (INV-11). A server can pass a runner closure that hands the job to its own queue or to `ServiceLifecycle`.

### 10.5 Secrets and model output

- **`Secret`**: a `struct` over a private `let` string. `description` and `debugDescription` are `"[REDACTED]"`; `customMirror` is empty (so `dump`, `Mirror`, `String(reflecting:)`, and most error trackers print nothing);
  `Encodable` writes `"[REDACTED]"` and there is no `Decodable`; it is not `ExpressibleByStringLiteral`, has no implicit conversion to `String`, and exposes one `reveal()` for adapter request code. `Secret(env: "OPENAI_API_KEY")` reads the
  environment when it is built, never at load. Adapters keep keys and key-bearing headers in `Secret`s, never plain properties (INV-27).
- **`ModelOutput`**: the type of `InvalidOutputError.raw` and `SquawkReport.output`. `description` is `"[model output: N chars]"`, with a `.text` accessor, an empty `customMirror`, and the same redacting `Encodable`.

## 11. Testing

`SquishlingTesting` is never imported by the main product, imports neither XCTest nor Testing, and needs no mocking library (INV-25).

### 11.1 The adapter contract

```swift
public protocol SquishAdapter: Sendable {
    var name: String { get }
    func complete(_ request: AdapterRequest) async throws -> AdapterResponse

    // Optional capabilities: protocol-extension defaults, still dynamically dispatched.
    func isAvailable() async -> Bool  // default: true
    var supportsImages: Bool { get }  // default: false
    var supportsJudgments: Bool { get }  // default: false
    func mediaTypes(for step: Step) -> Set<String>  // default: []
    func judge(_ request: JudgeRequest) async throws -> JudgeResponse  // default: throws ConfigurationError
}
```

`SquishAdapter` extensions supply `httpFailure(status:retryAfter:)` (429 to `RateLimitError`; 408, 413, 5xx, no status, or a success status to `LLMError`; 401, 402, 403, 404, 3xx to
`ConfigurationError`; other 4xx to `RequestRejectedError`), `contextLength(_:)` (default: only a structured `context_length_exceeded` code), and `sanitizedCause(_:)` (INV-03).
`AdapterRequest` holds label, model, provider, instructions, messages, the strict schema (as `JSONValue`), params, cache, and adapter name.
Adapters are stateless (value types or actors), `Sendable`, raise only the taxonomy or `CancellationError`, and keep credentials in `Secret`s.

### 11.2 `ScriptedAdapter`

```swift
import Squishling
import SquishlingTesting
import Testing

@Test func escalatesOnRateLimit() async throws {
    // A typed reply goes through the generated writer.
    let fake = ScriptedAdapter()
        .step(model: "claude-haiku-4-5") { $0.fail(.rateLimit(retryAfter: .seconds(30))) }
        .step(model: "claude-sonnet-5-5") { $0.reply(Triage(priority: .high, team: "api", note: nil)) }

    let triage = try await Squishling.withRuntime(.testing(adapter: fake)) {  // task-local, so tests run in parallel
        try await TicketTriager(customerTier: "free").triage(ticketText: "API down")
    }

    let expectedUserJSON = #"{"arguments":{"ticket_text":"API down"},"context":{"customer_tier":"free"}}"#
    #expect(triage.priority == .high)
    #expect(fake.requests.count == 2)
    #expect(fake.requests[0].userJSON == expectedUserJSON)
}
```

The same body works in XCTest. A rule selects by step, model, provider, adapter, attempt, sample, judge, apprentice, or arm. Replies are JSON text, a typed value, `nil`, an `Error`, a `Reply` (with
model and usage), or `fail(...)`. An unscripted request throws `UnscriptedRequestError` (not a `SquishlingError`, INV-25).

### 11.3 Helpers

`assertNoLLMCall { }`, `assertLLMCalls(2) { }`, and `forbidProviderCalls()` (a runtime whose adapter throws `ProviderCallError`) are plain `async throws` functions that throw `SquishTestFailure`, so every
framework reports them. `Squishling.stubResult(Triage.self) { ... }` builds a real schema-validated value through the writer and reader, and `Squishling.stubError(RateLimitError.self)` builds the real
class. `unit.squishPreview(TriageInputs(ticketText: "..."))` returns the system prompt, user JSON, and schema with **no request**, and `squishValidate`, `squishFallback(for:)`, `validReply(for:)`, and
`invalidReply(for:)` exercise one hook offline. Units are plain structs, so a test fakes a *caller* by putting a protocol in front of the unit.

**Optional `SquishlingTestingTraits`** (imports `Testing`, requires Swift 6.1 for `TestScoping`): `@Suite(.squishling(adapter: fake))`, which installs the runtime for each test, and a suite-wide
`.forbidProviderCalls` trait. They are thin wrappers over `withRuntime`.

## 12. Verification

**Runtime (F-VERIFY-01).** `Squishling.verify(units:)` returns a `VerificationReport` (`problems`, `warnings`) and `verifyOrThrow` throws `VerificationError`. It checks, with **no request and no user
callback run** (INV-20): every Definition's schema is strict and its patterns are in the ECMA subset, resolved escalation, params, cache, and harness are valid, harness and adapter names resolve, `callID`
inputs exist, `@SquishRescue` types are admissible, and adapters are buildable and `isAvailable()` (it builds the default adapter but never calls `complete`). Hook signatures need no runtime check: the compiler
type-checks the generated thunks.

**Which units?** Swift has no module initializers or class-list API, and no sound way to enumerate types, so verification takes an explicit list, and the unit registry only holds units that have **run**
(a lock-guarded set of metatypes, which Swift never unloads, so no weak map is needed). To avoid a hand-kept list, the optional `SquishlingUnitsPlugin` (a build-tool plugin using swift-syntax) scans
a target for `@Squishling` and generates `let allSquishUnits: [any SquishUnit.Type]`.

```swift
// Sources/Verify/Verify.swift: run with `swift run verify` in CI.
// Flags: --print-wire, --json. Exit code 1 with the problem list (paths, never values).
import Squishling
import SquishlingVerify

@main
struct Verify: SquishVerifyCommand {
    static let units: [any SquishUnit.Type] = [TicketTriager.self, InvoiceReader.self]  // or allSquishUnits
}
```

```swift
@Test func squishUnitsAreValid() throws {
    try Squishling.verifyOrThrow(units: [TicketTriager.self, InvoiceReader.self])
}
```

**Build time (a bonus, not a replacement).** The macros report compiler diagnostics (ids illustrative):

| Id | Severity | Meaning |
|---|---|---|
| `SQZ0001` | Error | `@Squish` is not an `async throws` method, or its return is not a `SquishSchemaType`. |
| `SQZ0002` | Error | A result uses a refused construct (open map, set, `T??`, class result, ...). |
| `SQZ0003` | Error | `@Field(pattern:)` is outside the ECMA-262 subset (names the path, never a value). |
| `SQZ0004` | Error | `model:` and `escalation:` declared at one level (dynamic path). |
| `SQZ0005` | Error | Reserved `params` key. |
| `SQZ0006` | Error | `provider:` without a model at the same level. |
| `SQZ0007` | Error | Ambiguous hook: several `@Squish` methods and no `for:` target. |
| `SQZ0008` | Error | `priority:` on some steps but not all. |
| `SQZ0009` | Error | A hook parameter label matches no input, or its return type is wrong for the hook. |
| `SQZ0010` | Error | Two members share a wire name. |
| `SQZ0011` | Error | A union branch has its own member named `type`. |
| `SQZ0012` | Error | A generated name collides with an existing or inherited member (INV-19). |
| `SQZ0013` | Error | A hook marker is outside the unit's primary declaration. |
| `SQZ0014` | Error | Apprentice and experiment on one method. |
| `SQZ0015` | Warning | A stored `var` default does not make a property optional. |
| `SQZ0016` | Warning | A recursive type has no terminating path. |
| `SQZ0017` | Warning | `@SquishWhen` with no `@SquishImpl`. |
| `SQZ1001` | Note | A unit has no `@SquishImpl`: a hardening candidate. |

Dynamic registration (the builder, configuration-driven steps) bypasses the compiler, which is why `verify()` stays.

## 13. Packaging and ecosystem

### 13.1 Package layout (names TBD)

```swift
// swift-tools-version: 6.0
import CompilerPluginSupport
import PackageDescription

let package = Package(
    name: "squishling-swift",
    platforms: [.macOS(.v13), .iOS(.v16), .tvOS(.v16), .watchOS(.v9), .visionOS(.v1)],
    products: [
        // Macros and core: the usual import.
        .library(name: "Squishling", targets: ["Squishling"]),
        // Engine, builder, and OpenAI-compatible adapter; no macros.
        .library(name: "SquishlingCore", targets: ["SquishlingCore"]),
        .library(name: "SquishlingTesting", targets: ["SquishlingTesting"]),
        .library(name: "SquishlingVerify", targets: ["SquishlingVerify"]),
        .library(name: "SquishlingFoundationModels", targets: ["SquishlingFoundationModels"]),
        .library(name: "SquishlingAnthropic", targets: ["SquishlingAnthropic"]),
    ],
    dependencies: [
        // Build-time, macro target only.
        .package(url: "https://github.com/swiftlang/swift-syntax.git", "600.0.0"..<"700.0.0")
    ],
    targets: [
        .macro(
            name: "SquishlingMacros",
            dependencies: [
                .product(name: "SwiftSyntaxMacros", package: "swift-syntax"),
                .product(name: "SwiftCompilerPlugin", package: "swift-syntax"),
            ]
        ),
        .target(name: "SquishlingCore"),  // no dependencies
        .target(name: "Squishling", dependencies: ["SquishlingCore", "SquishlingMacros"]),
        .target(name: "SquishlingTesting", dependencies: ["SquishlingCore"]),
        .target(name: "SquishlingVerify", dependencies: ["SquishlingCore"]),
        .target(name: "SquishlingFoundationModels", dependencies: ["SquishlingCore"]),
        .target(name: "SquishlingAnthropic", dependencies: ["SquishlingCore"]),
        .testTarget(name: "SquishlingTests", dependencies: ["Squishling", "SquishlingTesting"]),
    ]
)
```

- **The macro target is not linked into an app.** SwiftPM builds `SquishlingMacros` as a compiler plugin executable that runs inside the compiler, in a sandbox, so swift-syntax never reaches the app binary
  or a deployed server image. A project that imports only `SquishlingCore` resolves swift-syntax but never builds it.
- **The honest cost.** Macros add build time: swift-syntax compiles from source on a clean build (minutes; SwiftPM 6.1+ can use prebuilt swift-syntax with an experimental flag, to be re-checked), and each `@Squishling` expansion is small (milliseconds). Xcode asks the user to
  "Trust & Enable" a macro the first time, and CI passes `-skipMacroValidation`. The macro-free `SquishlingCore` and builder (section 7.5) exist for teams that disallow macros, for fast CI jobs that
  only run the engine, and for toolchains where macros are unavailable. The swift-syntax range is the widest tested, to avoid resolution conflicts with other macro packages.
- **Packages with third-party dependencies are separate packages.** SwiftPM resolves every dependency of a package, even for a product you do not import, unlike Maven, NuGet, or npm optional dependencies. So `SquishlingSwiftLog`, `SquishlingOpenTelemetry`,
  `SquishlingVapor`, `SquishlingHummingbird`, `SquishlingAnyLanguageModel`, and `SquishlingTestingTraits` live in their own repositories. Products that need only the platform (FoundationModels, the native Anthropic adapter) are products of the main package.
  Package traits (SE-0450, Swift 6.1) could fold these together later (open question Q-7).
- Versions track the shared spec version, with per-package patch levels. Releases are tagged. `Package.resolved` is committed for this repository's own CI, which pins swift-syntax (SwiftPM ignores it for consumers, so it never constrains them, section 13.6); an application commits its own.

### 13.2 Dependency budget

**Required third-party runtime dependencies of `Squishling` and `SquishlingCore`: none.** Only the platform is used:

| Required (platform) | Why | Alternative considered | Invariant protected |
|---|---|---|---|
| `Foundation`: `URLSession` (and `FoundationNetworking` on Linux and Windows), `URL`, `Date`, `UUID`, `NSLock`, `ProcessInfo`, `FileManager` | The OpenAI-compatible adapter's transport, call ids, locks, the environment, file sizes | AsyncHTTPClient or Alamofire (a heavy dependency and not an HTTP-free core) | INV-02, INV-26 |
| Swift concurrency (`Task`, `TaskLocal`, `async let`, task groups) | Routing state, samples, cancellation | Combine, GCD wrappers | INV-21 |
| `os` (`Logger`, `OSSignposter`), behind `#if canImport(os)` | In-box logging and signposts on Apple platforms | swift-log as a requirement | INV-26 |
| **In-house** `JSONValue` parser and writer | Ordered objects (provider-visible JSON in declared order), exact number text (`Int64`, `Decimal`, `3.0` vs `3`), parse errors as positions with **no response text** (`JSONSerialization` and `JSONDecoder` messages can quote input and differ across Apple, swift-foundation, and corelibs), depth guard 100 | `JSONSerialization` / `JSONDecoder` (unordered `Dictionary`, lossy numbers, platform-varying messages) | INV-09, INV-05, F-SCHEMA-06 |
| **In-house** `SchemaValidator` (13.3) | Local validation of the strict dialect | A third-party JSON Schema package (13.3) | INV-01, INV-05 |
| **In-house** `EcmaPattern` (5.8) | ECMA-262 `pattern` on every platform, linear time | `NSRegularExpression` (ICU semantics, no timeout), `Regex` (Unicode semantics, backtracking) | INV-05 |
| **In-house** `SHA-256` (about 70 lines, tested against the NIST vectors) | Experiment buckets and file de-duplication (not security) | `CryptoKit` (Apple only) or `swift-crypto` (BoringSSL, a heavy dependency for one digest) | INV-26 |
| In-house `Secret`, errors, engine, `overlay` | Squishling policy | none | INV-01, INV-08, INV-27 |

**Build-time only (never in an app's link graph).** `swift-syntax` (`SwiftSyntaxMacros`, `SwiftCompilerPlugin`; the plugin-based tests also use `SwiftSyntaxMacrosTestSupport`, dev-only). A deployed binary contains none of it.

**Optional packages (each buys one thing).**

| Package | Depends on | What it buys | Why not core | Invariant |
|---|---|---|---|---|
| `SquishlingFoundationModels` (a product) | the `FoundationModels` system framework | Apple's on-device model, no key and no network | Platform-gated, a provider-facing client (P8) | INV-02 |
| `SquishlingAnthropic` (a product) | none (`URLSession`) | Anthropic Messages natively: prompt caching (INV-17), thinking params | A provider-facing adapter | INV-02, INV-17 |
| `SquishlingTesting` (a product) | none | `ScriptedAdapter`, assertions, previews | Test code stays out of production | INV-25 |
| `SquishlingVerify` (a product) | none | `SquishVerifyCommand`, the `--print-wire` report | CLI plumbing | INV-20 |
| `SquishlingSwiftLog` (a package) | `swift-log` | A `Logger` bridge for Vapor and Hummingbird | A server concern | INV-26 |
| `SquishlingOpenTelemetry` (a package) | `opentelemetry-swift` | Spans as an outer-loop agent | An exporter is another place data leaves | INV-09, INV-26 |
| `SquishlingVapor`, `SquishlingHummingbird` (packages) | `vapor`, `hummingbird` | `app.squishling`, `withRuntime` middleware, request id to `call_id`, `File.asSquishFile()`, `verify()` on boot | Web coupling | INV-26 |
| `SquishlingAnyLanguageModel` (a package, Extended) | `AnyLanguageModel` | Many local and hosted back ends through one FoundationModels-shaped API | An ecosystem adapter that is not yet settled | INV-02 |
| `SquishlingTestingTraits` (a package) | none beyond `Testing` | `.squishling(adapter:)` suite traits | A `Testing` import | INV-25 |
| `SquishlingUnitsPlugin` (a package, Extended) | `swift-syntax` | Generated unit list for `verify` | A build-tool plugin | INV-20 |
| `SquishlingJSONSchema` (not planned, Q-5) | a JSON Schema library | Arbitrary raw JSON Schema | Only if needed | INV-05 |
| Provider SDKs (OpenAI, Anthropic, Google) | the SDK | Provider-specific features | Never in core | INV-02, INV-26 |

### 13.3 The JSON Schema validator decision

**Decision: an in-house validator for a closed keyword set, and no JSON Schema package in core.** This overrides the guide's
default ("a hand-rolled validator is a larger risk than the dependency"), as the C# and TypeScript ports did, for these reasons:

1. **The schema is ours.** The macros emit every schema. The dialect is closed: `type`, `properties`, `required`, `additionalProperties: false`, `items`, `prefixItems`, `enum`, `anyOf`, local `$ref`/`$defs`,
   `minLength`/`maxLength`, `pattern`, `minimum`/`maximum`, `minItems`/`maxItems`, `format` (`date-time`, `date`, `uuid`, `uri`), and the local-only `if`/`then`/`else`, `dependentRequired`, `dependentSchemas`. That is
   about 700 lines, not a general validator.
2. **A library would not give INV-05 anyway.** `pattern` needs `EcmaPattern` whichever validator runs, integer coercion (F-SCHEMA-06) and the paths-never-values message format (INV-09) are ours to control, and the Swift
   JSON Schema packages are young, vary in draft support and regex handling, and would pull in a transitive tree on the path that touches model output.
3. **Honest scope.** A raw schema (F-SCHEMA-10) is accepted only if every keyword is in the set above; otherwise `ConfigurationError` lists the unsupported keyword *paths*. Refusing is consistent with INV-05: a keyword
   that cannot be enforced locally cannot be relied on.

**Mitigation.** The validator, the parser, and the pattern matcher are covered by (a) the shared conformance suite, (b) the applicable subset of the official JSON-Schema-Test-Suite, run in CI as a dev-only fixture, and (c) a fuzz
test comparing the validator with the generated reader and the matcher with a reference ECMA engine (JavaScriptCore on Apple, in CI only). If a gap appears, the answer is an optional `ISchemaValidator`-style package, not a core dependency (Q-5).

### 13.4 Adapters

The OpenAI-compatible adapter is in core and is the way to reach every hosted and local OpenAI-style endpoint. It is built on `URLSession` and a `URLSessionDataDelegate`, **not** on `bytes(for:)`, so one path works on every platform
and the limits are enforced while streaming: the delegate refuses a redirect (a 3xx is a `ConfigurationError` and a key never follows a redirect), sends `Accept-Encoding: identity` and cancels any response with another `Content-Encoding`
(classifying a failure status first), counts bytes against `maxResponseBytes` and cancels at the cap, and applies `totalTimeout`. It refuses plain `http` to a non-loopback host (`localhost`, `127.0.0.0/8`, `[::1]`) unless
`allowInsecureHTTP`. Limit errors are non-retried `LLMError`s naming the limit, never the URL or body. On Linux, `import FoundationNetworking` is conditional, and cancellation uses `withTaskCancellationHandler` around a continuation. On Apple
platforms, App Transport Security independently blocks non-HTTPS traffic, so a loopback Ollama needs `NSAllowsLocalNetworking`, and `allowInsecureHTTP` also needs an ATS exception (documented, not worked around).

**Supported adapters**

| Adapter | Package | Reaches | Tier | Notes |
|---|---|---|---|---|
| **OpenAI-compatible** | `SquishlingCore` | OpenAI, Azure OpenAI, Ollama, vLLM, LM Studio, Together, Groq, OpenRouter, and any Chat Completions server | Core | `URLSession` only. Modes `structuredOutput: .jsonSchema` (default), `.jsonObject`, `.none`. F-ADAPT-07. |
| **Apple FoundationModels (on-device)** | `SquishlingFoundationModels` | The system language model on Apple Intelligence devices (macOS, iOS, visionOS 26+) | Core (the ecosystem adapter, F-ADAPT-08) | See below. Mirrors Ruby's `squishling-apple_fm`. |
| **Anthropic Messages (native)** | `SquishlingAnthropic` | Claude models, with prompt caching and thinking params | Extended | `URLSession` only. Needed because the OpenAI-compatible endpoint hides caching (INV-17). |
| **AnyLanguageModel** | `SquishlingAnyLanguageModel` | Whatever `AnyLanguageModel` supports (a FoundationModels-shaped multi-provider client) | Extended, pending a spike | Adapt an aggregator, not a single provider SDK (P8). |
| **Scripted** | `SquishlingTesting` | Your tests | Core | A real adapter (INV-25). F-TEST-01. |
| **Your own** | yours | anything | Core | One method, plus the registry (F-ADAPT-03). |

**Why `FoundationModels` is the ecosystem adapter, and what is not adapted.** Swift has no dominant multi-provider client the way Java has Spring AI or Python has LiteLLM. The platform's own on-device model, and its `@Generable` guided
generation, is the de-facto structured-output API for Apple developers, and it is the one provider that cannot be reached over HTTP at all, so it is the adapter the core genuinely cannot replace. The adapter:

- converts the strict JSON Schema to a `DynamicGenerationSchema` for the supported subset, and refuses what it cannot express with a `ConfigurationError` naming paths (never values). The on-device decoder guides *structure*; **local validation is still the guarantee** (INV-05), and it still enforces `pattern` and `format`.
- reports `isAvailable()` from the system model's availability, so `adapter: .candidates([.foundationModels, .openAICompatible(...)])` (F-ADAPT-04) uses the device when it can and the cloud otherwise;
- maps an exceeded context window to `LLMError` (a bigger model may take it, so an escalation `[Step("apple.on-device", adapter: "apple"), Step("claude-sonnet-5-5")]` moves on), a guardrail refusal to `RequestRejectedError`, and sets no token usage the framework does not report;
- sends no images (`supportsImages` false) and ignores `params` it cannot honor with a `verify()` warning.

Type names and error cases follow the SDK at the time of writing and are re-checked in the spike (open question Q-6). Popular single-provider SDKs (the community OpenAI and Anthropic clients) are **not** adapted: the OpenAI-compatible adapter already reaches the same endpoints, and wrapping an
SDK adds a dependency and a second error classification for no reach.

`@Generable` types are not required. A `@SquishResult` type may also be `@Generable` (the two macros do not conflict), and bridging an existing `@Generable` type's schema into a `SquishSchemaType` is an open question (Q-6).

### 13.5 Toolchain, platforms, and layout

- **Swift 6.0 is the floor**, for function-body macros (SE-0415), `#isolation` (SE-0420), and Swift 6 `Sendable` checking. **6.2 is recommended**, for caller-isolation by default (SE-0461) and better macro diagnostics. Consumers may build in Swift 5 mode and get warnings instead of errors.
- **Apple floors: macOS 13, iOS 16, tvOS 16, watchOS 9, visionOS 1.** `ContinuousClock`/`Duration` need 13/16, and `Task`, `TaskLocal`, and async `URLSession` are covered by back-deployment.
  The FoundationModels product requires the OS 26 generation at its own availability annotation.
- **Linux**: Swift 6.0+ on Ubuntu and Amazon Linux, CI-tested, with `FoundationNetworking`. **Windows**: Swift 6 builds, best effort and Extended (a CI job once a user needs it); `URLSession` goes through `FoundationNetworking`. WebAssembly and Embedded Swift are not targeted (no `URLSession`); a custom adapter could serve them.
- **Source layout**: `Sources/Squishling` (umbrella and macro declarations), `Sources/SquishlingMacros`, `Sources/SquishlingCore` (`Definition`, engine, `JSON`, `Schema`, `Adapters`, `Errors`, `Secret`), and `Tests`. Public API is reviewed with `swift package diagnose-api-breaking-changes`.

### 13.6 Tooling and style

Everything here is **development-only**: none of it is a runtime dependency, none of it is a row of the dependency budget (13.2), and
the package's own dependency graph stays exactly `swift-syntax` (INV-26). The Ruby gem's bar is `bundle exec rake` plus the exhale gate. The
Swift port's bar is one command, `Scripts/check`, that does the same jobs with the ecosystem's own tools. Tool versions are pinned in the
repository, so a clean checkout behaves like CI.

**Formatter choice.** Apple's **swift-format**, not SwiftFormat (Nick Lockwood). It ships in the toolchain from Swift 6.0 as `swift format`
(nothing to install, and its version moves with the compiler), it is built on the same swift-syntax the macros use, and it is the
formatter the Swift project maintains. SwiftFormat has more rules, but it is a second parser to install and pin. The profile is the
default one with two settings changed: **4-space indentation** (the spec's snippets and Xcode's default) and a **120-column** line (the
default of 100 splits the long labeled signatures a macro-based API has). Every code block in this spec has been passed through
`swift format` with this profile and `swift format lint --strict`, which is the rule the guide sets.

| Concern | Tool, settings, and thresholds | Why |
|---|---|---|
| Formatter | swift-format (toolchain `swift format`), `.swift-format` below: 4 spaces, 120 columns, `respectsExistingLineBreaks`. CI check mode: `swift format lint --strict --recursive Package.swift Sources Tests` (exits non-zero on any diff or diagnostic). `.editorconfig` mirrors the width and indent for other editors. | The ecosystem default, no install, and the same parser as the macros. One formatter, and SwiftLint's layout rules are disabled so no second tool disagrees. |
| Linter and static analysis | swift-format's lint rules (including `NeverForceUnwrap`, `NeverUseForceTry`, `NeverUseImplicitlyUnwrappedOptionals`, `OrderedImports`) plus **SwiftLint** in `strict: true` mode (a warning is an error), with the opt-in rules and three custom rules in `.swiftlint.yml` below. Suppressions are `// swiftlint:disable:next <rule> -- <reason>` only, and `Scripts/check-suppressions` fails any `swiftlint:disable` that has no `--` reason or is file-wide, and any `swift-format-ignore` with no reason comment above it. | swift-format lints style, SwiftLint catches the semantic smells (`first_where`, `unhandled_throwing_task`). The custom rules turn three design invariants into lint: no `Mirror(reflecting:)` (section 1), no `JSONEncoder` or `JSONDecoder` in core (D-10), and `URLSession` only inside adapters (INV-02). |
| Type and nullability checking | The compiler, **Swift 6 language mode** (`swiftLanguageModes: [.v6]`: complete data-race safety, so `Sendable` and isolation errors are errors), `-Xswiftc -warnings-as-errors` in CI, and the upcoming features `ExistentialAny` (every protocol type is spelled `any P`) and `InternalImportsByDefault`. Optionals are the nullability system: force unwrap, `try!`, and implicitly unwrapped optionals are lint errors in `Sources` (tests use `try #require`). | Section 8.4's concurrency guarantees are checked by the compiler, not by convention. Strict flags go in CI, never in `Package.swift` as `unsafeFlags`, which would make the package unusable as a dependency. |
| Test framework | **swift-testing** for every test: `@Test`, `#expect`, `try #require`, parameterized `arguments:`, and tags. XCTest only where Testing has no equivalent: `assertMacroExpansion` (swift-syntax's macro test support) and performance `measure`. The scripted adapter is installed per test with `Squishling.withRuntime(.testing(adapter: fake))` (task-local, so tests run in parallel), and `forbidProviderCalls()` is the default for a suite that is not a live test (11.2). | The ecosystem default for Swift 6, and a task-local runtime needs no global reset between tests. |
| Property or fuzz tests | Seeded, in-tree generators over a `SplitMix64` `RandomNumberGenerator` and parameterized `@Test(arguments:)`, with the seed in the failure message. Targets: the JSON parser (round trip, depth guard, errors never quote input), the schema validator against the generated reader (13.3), the reply parser (code fences, truncation), and `EcmaPattern` against a reference ECMA engine (JavaScriptCore on Apple, the golden corpus on Linux). A nightly Linux job runs the same targets as libFuzzer (`-sanitize=fuzzer`) for a fixed time budget. | No property-testing dependency to pin, and a failing seed replays anywhere. The fuzz job is not a pull-request gate. |
| Conformance runner | One `@Test(arguments:)` over the shared fixtures in `Tests/SquishlingTests/Fixtures/conformance/` (a pinned git submodule of the shared repo, loaded as a test resource). Each case decodes its `definition` into a `SquishDefinition` through the builder (7.5), scripts a `ScriptedAdapter`, and checks the result or error and the recorded requests. The case `id` is the test's display name, and a case with a `covers` ID absent from this spec fails the run. | The builder is what the suite uses (7.5), so the suite needs no macros and runs on the fast job. |
| Coverage | `swift test --enable-code-coverage`, then `llvm-cov` via SwiftPM's codecov JSON (`swift test --show-codecov-path`) and `jq`. Floor: **90% of lines** over `Sources/`, the Ruby gem's own SimpleCov floor, and never lowered to get green. Region coverage is reported, not gated. | llvm-cov is the toolchain's own, and the macro target counts because `assertMacroExpansion` runs it in-process. |
| Duplication and complexity | **jscpd** for duplication (`minLines` 8, `minTokens` 70, `threshold` 0, whole-codebase sweep, tests included, fixtures ignored), and SwiftLint for complexity: `cyclomatic_complexity` 10 (case statements ignored, so a `switch` over the error taxonomy is not penalized), `function_body_length` 40, `function_parameter_count` 6, `type_body_length` 300, `file_length` 500. With `strict`, the warning level is the gate. | The stand-in for exhale. SwiftLint ships the complexity metrics, and jscpd is the common token-based duplicate finder that reads Swift. A rare exception is a named suppression with a reason. |
| Supply chain | `Package.resolved` committed and enforced with `--force-resolved-versions` (it pins swift-syntax for this repository's own builds, and SwiftPM ignores it for consumers). `osv-scanner scan --lockfile Package.resolved` fails on a known advisory. Dependabot (`package-ecosystem: swift`) opens bump pull requests. `Scripts/check-dependencies` runs `swift package show-dependencies --format json` and fails unless the graph is exactly `swift-syntax` with an Apache-2.0 license. Release tags are signed. | SwiftPM has no audit command, so the lockfile is audited by OSV. The dependency check enforces INV-26 as code and doubles as the license check. |
| CI matrix | GitHub Actions: macOS (Xcode with Swift 6.0, the floor, and the latest Xcode) and Linux (`swift:6.0` and latest `swift` containers on Ubuntu 24.04, plus Amazon Linux 2023 on release tags). Every leg runs `swift build` and `swift test`. Format, lint, coverage, duplication, and docs run once, on the latest Linux leg, because swift-format output varies between toolchain versions. A release job builds the sample consumer package from a clean checkout of the tag and runs `swift package diagnose-api-breaking-changes` (13.5). Windows is added with its job (Q-12). A nightly job runs `swift package update` and the full tests to catch dependency drift. | The floor and the latest toolchain bound the supported range (13.5), and both operating systems run the platform-specific code (`FoundationNetworking`, `os`). |
| One command | `Scripts/check` (below). The inner loop alone is `swift build && swift test`. It also compiles the Swift code fences of the README and `docs/` (`Scripts/check-docs`: `swiftc -typecheck` against the built modules and the macro plugin), so the docs cannot rot. | The equivalent of `bundle exec rake`: one command, the same one CI runs. |

**Why no snapshot-testing package.** Prompts, schemas, and request bodies are asserted exactly, as text, by conformance fixtures, and macro
expansions are asserted inline by `assertMacroExpansion`. A snapshot library would add a second golden-file mechanism and a dev dependency
for no new coverage.

**Configuration sketch.** The key lines of each file. `.swift-format`:

```json
{
  "version": 1,
  "lineLength": 120,
  "indentation": { "spaces": 4 },
  "respectsExistingLineBreaks": true,
  "prioritizeKeepingFunctionOutputTogether": true,
  "rules": {
    "NeverForceUnwrap": true,
    "NeverUseForceTry": true,
    "NeverUseImplicitlyUnwrappedOptionals": true
  }
}
```

`.editorconfig`:

```ini
root = true

[*]
charset = utf-8
end_of_line = lf
insert_final_newline = true
trim_trailing_whitespace = true

[*.swift]
indent_style = space
indent_size = 4
max_line_length = 120

[*.{json,yml}]
indent_style = space
indent_size = 2
```

`.swiftlint.yml`:

```yaml
strict: true  # every warning fails the run
included: [Sources, Tests]

# swift-format owns layout; no second tool may disagree with it.
disabled_rules:
  - line_length
  - opening_brace
  - statement_position
  - trailing_comma
  - trailing_whitespace
  - vertical_whitespace

opt_in_rules:
  - fatal_error_message
  - file_name
  - first_where
  - force_unwrapping
  - implicitly_unwrapped_optional
  - private_over_fileprivate
  - redundant_nil_coalescing
  - unhandled_throwing_task

cyclomatic_complexity: { warning: 10, error: 15, ignores_case_statements: true }
function_body_length: { warning: 40, error: 60 }
function_parameter_count: { warning: 6, error: 8 }
type_body_length: { warning: 300, error: 500 }
file_length: { warning: 500, error: 800 }

custom_rules:
  no_mirror:
    name: "No runtime reflection"
    regex: '\bMirror\(reflecting:'
    message: "Reflection is banned (section 1); the macro emits the schema."
  no_json_coders:
    name: "No JSONEncoder or JSONDecoder in core"
    regex: '\bJSON(En|De)coder\b'
    message: "Use the in-house JSONValue (D-10, INV-09)."
    included: "Sources/SquishlingCore"
  urlsession_only_in_adapters:
    name: "URLSession only in adapters"
    regex: '\bURLSession\b'
    message: "Only an adapter touches a provider (INV-02)."
    included: "Sources"
    excluded: "Sources/(SquishlingCore/Adapters|SquishlingAnthropic)/"
```

`.jscpd.json`:

```json
{
  "path": ["Sources", "Tests"],
  "format": ["swift"],
  "ignore": ["**/Fixtures/**"],
  "minLines": 8,
  "minTokens": 70,
  "threshold": 0,
  "gitignore": true,
  "reporters": ["console"]
}
```

The compiler settings, as a fragment of `Package.swift` (13.1 shows the whole manifest). Warnings-as-errors is a CI flag and is not here,
because `unsafeFlags` would stop other packages from depending on this one. When the floor reaches Swift 6.2, the per-target setting
`.treatAllWarnings(as: .error)` (SE-0480) can replace it, which also keeps a dependency's own warnings from failing this build.

```swift
let strictSettings: [SwiftSetting] = [
    .enableUpcomingFeature("ExistentialAny"),
    .enableUpcomingFeature("InternalImportsByDefault"),
]

let package = Package(
    name: "squishling-swift",
    targets: [
        .target(name: "SquishlingCore", swiftSettings: strictSettings),
        .target(name: "SquishlingTesting", dependencies: ["SquishlingCore"], swiftSettings: strictSettings),
    ],
    swiftLanguageModes: [.v6]
)
```

`Scripts/check`, the one command (`Scripts/check-coverage 90` runs the `jq` filter that sums covered and total lines of `/Sources/` files in
the codecov JSON and fails below the floor):

```bash
#!/usr/bin/env bash
set -euo pipefail

# Format (check mode) and lint. Any diagnostic fails the run.
swift format lint --strict --recursive Package.swift Sources Tests
swiftlint lint --strict --quiet
Scripts/check-suppressions

# Build and test: warnings are errors, dependencies exactly as pinned.
flags=(--force-resolved-versions -Xswiftc -warnings-as-errors -Xswiftc -skipMacroValidation)
swift build "${flags[@]}"
swift test "${flags[@]}" --enable-code-coverage

# Gates on the result.
Scripts/check-coverage 90
Scripts/check-dependencies
Scripts/check-docs
npx --yes "jscpd@${JSCPD_VERSION}" --config .jscpd.json
```

**Style conventions** (the formatter settles layout, so these cover only what it cannot):

- **Names follow the Swift API Design Guidelines, with acronyms in capitals**: `callID`, `requestID`, `allowInsecureHTTP`, `JSONValue`,
  `withCallID`. A unit is a noun for its role (`TicketTriager`, `InvoiceReader`), an entry point is a verb phrase (`triage(ticketText:)`),
  a `@SquishWhen` hook reads as the condition (`needsModel`), and a `@SquishValidate` or `@SquishCheck` hook names the rule it enforces
  (`enterpriseNeverLow`). Result types and enum cases are `UpperCamelCase` and `lowerCamelCase`. Never write a snake_case Swift identifier
  to get a wire name: the wire spelling comes from the one policy (5.7) or an explicit `wire:`.
- **Wire names appear only as string literals**: in `@Field(wire:)`, `@SquishContext(wire:)`, fixtures, and test expectations (the
  `ticket_text` key in the 11.2 test). Production code never builds a key by string concatenation.
- **Attributes sit on their own line** above a `func`, `struct`, or `enum`. A trailing comment has two spaces before `//` and is never
  aligned with its neighbours, and a long one moves above the line. There is no hand alignment anywhere, since the formatter would
  not keep it.
- **One primary type per file, and the file is named for it** (SwiftLint `file_name`), so an `@main` command is `Verify.swift`, never
  `main.swift` (`@main` is an error in a file named `main.swift`).
- **Test names state behavior**: `@Test func escalatesOnRateLimit()` in a suite named for its subject (`EscalationTests`). A test that
  pins an invariant or feature says so in its display name (`@Test("INV-06: attempts come from the steps")`), and conformance cases use
  the fixture `id`. Tests never use `try!`, a force unwrap, or a skipped assertion to pass.
- **A suppression names its rule and its reason on one line**: `// swiftlint:disable:next <rule> -- <why>`, citing a feature,
  invariant, or deviation ID where one applies (the `Step` initializer in 7.1 is the one planned example). Never file-wide, never
  unexplained, and a suppression is a review item.
- **Public API is documented with `///`** (DocC; this spec's snippets elide the comments), a `// MARK:` splits a long unit, and a `///`
  comment is never a purpose (F-DECL-02).

## 14. Invariant conformance

| ID | How this design satisfies it |
|---|---|
| INV-01 | The macros emit only strict schemas (every property required, `additionalProperties: false`, in root, nested objects, `items`, `$defs`, union branches, every `$ref` target). There is no `strict` switch. Refusals are in 5.1, most by the missing protocol conformance, and a raw schema is checked by `SchemaStrictness` and refused with JSON paths. |
| INV-02 | Only `SquishAdapter` implementations touch a provider or `URLSession`. Core imports no SDK and no HTTP library. Built-in and custom adapters share `AdapterRegistry`. The adapter protocol is `Sendable` and stateless. |
| INV-03 | `httpFailure` and `contextLength` classify in the adapter. The engine matches only on the error classes (`LLMError`, `RateLimitError`, `ConfigurationError`, `RequestRejectedError`) and never reads a status, code, or message. |
| INV-04 | Every return (LLM, `@SquishImpl`, `@SquishFallback`) is written, validated against the schema, and re-read as a fresh value (5.9). |
| INV-05 | The in-house validator checks every reply locally. Conditional keywords are local-only and stripped before the schema reaches an adapter. `EcmaPattern` gives ECMA-262 `^`/`$` semantics in linear time, and unsupported syntax fails the build or the schema build with the path (5.8, 13.3). |
| INV-06 | Attempts come from `Step.attempts` only. `model:` is one attempt. There is no retry count, and levels replace, never merge. |
| INV-07 | The budget is checked before each request against the call's own tally. A request in flight is never cut short by it. `BudgetExhaustedError` is an `InvalidOutputError`. |
| INV-08 | One `SquishlingError` base. User hooks are called directly and never wrapped, and `CancellationError` propagates bare. The apprentice shadow run is the reference's documented exception. |
| INV-09 | Output leaves only through `InvalidOutputError.raw` (a redacting `ModelOutput`), `@Squawk`, an agent's `report`, and an apprentice's `report`. Messages and logs carry positions and paths, and the in-house parser's errors never quote the reply. Telemetry carries no input or output. |
| INV-10 | The shadow run is a separate `Task` started after the caller's value exists. Every failure goes to the report hook's `error` and `SquishLogger`. |
| INV-11 | The challenger builder has no members for fields, validators, fallback, predicate, or sanitizers. Assignment is a stateless SHA-256 bucket. A failing challenger reverts to the champion and never fails the call. |
| INV-12 | The run gives each call a UUID `CallID` and each request `"<call_id>.<n>"` (a lock-free counter on the orchestrating task). It goes to agents, squawk, and reports, never to the provider. |
| INV-13 | The invoker sends one final report for a `BudgetExhaustedError` or `DisagreementError`, tracked by a per-call flag, before the fallback runs. |
| INV-14 | `PayloadPipeline` normalizes, sanitizes, then serializes, in that order, on the caller's task. Every refusal is one `InputRejectedError` with paths. |
| INV-15 | `SquishImage` and `SquishDocument` have a concealing `description`, an empty `customMirror`, a describing `Encodable`, and no `Decodable`. Bytes reach only the adapter's content part. |
| INV-16 | Only arguments, `@SquishContext` members, handoff context, and generated source constants leave. A type that does not conform to `SquishInputValue` does not compile, and `@SquishData` and a hand-written conformance are the explicit opt-ins. |
| INV-17 | `defaultCache` is `.system`: the cache point ends the system prompt, and `.request` is opt-in. `scope` never reaches a provider. |
| INV-18 | Reserved `params` keys are `SQZ0005` and refused at runtime. A `cache_control` param is refused by adapters that own `cache`. |
| INV-19 | The compiler rejects redeclared members and requires `override`. Macro-added names are fixed and prefixed, `SQZ0012` covers the rest, and `@Squishling` adds no stored property, so the memberwise initializer is unchanged. |
| INV-20 | `verify()` inspects Definitions only. It never calls `complete` or a user hook, and hook signatures are type-checked by the compiler. |
| INV-21 | Routing state is a `TaskLocal`. Shared state is lock-guarded. Only adapter requests of samples run in child tasks, and every callback runs on the calling task (8.4). |
| INV-22 | `around` gets an `OuterLoopCall` and returns `Usage`, so output cannot reach it. Output reaches an agent only through `OuterLoopReporting.report`. |
| INV-23 | Harnesses return `Produced<R>` (no public initializer), so validation cannot be skipped. `@SquishFallback` is the only fallback. `@SquishRescue` only wraps the implementation and only hands off. |
| INV-24 | `ConfigurationError` and `InputRejectedError` are never retried, escalated, or given to a fallback, by one `catch let e as ConfigurationError` filter in the engine. |
| INV-25 | `SquishlingTesting` is optional and imports no test framework. `ScriptedAdapter` is a real `SquishAdapter`. Its errors conform to `Error`, not `SquishlingError`. |
| INV-26 | The core has zero third-party runtime dependencies and no provider SDK or HTTP library. swift-syntax is build-time only, and optional packages stay in their own products and packages (13.2). |
| INV-27 | Credentials live in `Secret`. Errors carry class names and statuses, never a provider's body or message. `ProviderFailure` is the sanitized stand-in for `cause`, and `os.Logger` fields default to private. |

## 15. Deviations from Ruby, and open questions

### Deviations

| # | Deviation | Reason |
|---|---|---|
| D-1 | Async only; no synchronous entry point | I/O-bound, and sync-over-async blocks a cooperative thread pool. |
| D-2 | A thrown "not implemented" error in `@SquishImpl` is **not** a route trigger | A bodyless method is the signal, and a runtime one would route a real bug silently to the LLM (the guide forbids it). |
| D-3 | A raw JSON Schema is accepted only within the supported keyword set | We must enforce locally what we send (INV-05). Q-5. |
| D-4 | A multi-branch union is a typed enum, not a plain hash | The type system gives a typed, exhaustive result. The wire (`anyOf` with a `type` discriminator) is F-SCHEMA-12. |
| D-5 | A tuple is a fixed `SquishTuple`; no open `of:` rest | A typed rest has no Swift form. Use an array of structs. |
| D-6 | No `Klass.call` shorthand; `callAsFunction` is the default entry | No such convention for types in Swift. |
| D-7 | Hooks are marker methods, not blocks | Macro attributes cannot hold callables, and named methods keep the unit navigable. |
| D-8 | Hooks must be in the unit's primary declaration, not an extension | A macro sees only its own declaration. A marker in an extension is `SQZ0013`. |
| D-9 | The runtime comes from a task-local scope, then the process default | A zero-argument `TicketTriager(...)` has to work in scripts and tests, and a server scopes per request. Q-9. |
| D-10 | JSON is parsed and written in-house, not by `JSONSerialization` or `JSONDecoder` | Ordered output, exact numbers, and positions-only errors (INV-09). |
| D-11 | `pattern` runs in Unicode mode on scalars through a linear-time NFA | Parity with the TypeScript port's `u` flag, and no ICU or backtracking. |
| D-12 | `capture_context`/`with_context` are dropped | Task-locals flow into child tasks, so there is nothing to bridge. |
| D-13 | A failing sample cancels its sibling request | A consequence of structured concurrency. A budget never cancels a request. |
| D-14 | No auto-filled unit registry; `verify` takes a list (or a generated one) | Swift has no module initializers or sound type enumeration. |
| D-15 | `retryAfter` is a `Duration?`, not integer seconds | The Swift-native duration type. The adapter parses the header as seconds. |
| D-16 | A shadow run swallows the developer's own `when`/`compare`/`key` errors into the report hook | The reference's deliberate exception (INV-10). Not new. |

### Open questions

| # | Question | Recommendation |
|---|---|---|
| Q-1 | Does the toolchain accept a bodyless `func` with a body macro in a struct (SE-0415's `@Remote` example suggests yes)? | Spike on 6.0 and 6.2 before anything else. If it is rejected, fall back to a freestanding placeholder body (`{ try await #llm }`), which keeps everything but makes Stage B touch the declaration. |
| Q-2 | Hooks in extensions would let a unit span files. Can an extension macro or a unit-list plugin make them visible? | Keep the one-declaration rule (it is the product's thesis) with the `SQZ0013` guard. Revisit only if long units hurt in practice. |
| Q-3 | swift-syntax build time and Xcode's macro trust prompt are real friction. | Ship `SquishlingCore` and the builder as the macro-free path, document `-skipMacroValidation` for CI, and adopt prebuilt swift-syntax when it leaves experimental. Measure the clean-build cost on the spike. |
| Q-4 | Isolation inheritance: pre-6.2 a nonisolated `async` method hops to the global executor, so hooks do not run on the caller's actor. | Use `#isolation` in the engine now, document `@MainActor` units, and recommend 6.2's `NonisolatedNonsendingByDefault`. Test a `@MainActor` view-model case in the conformance suite. |
| Q-5 | Is an in-house validator, parser, and matcher (about 1,200 lines) the right trade against a young third-party JSON Schema package? | Keep it, gated by the conformance suite, the JSON-Schema-Test-Suite subset, and the fuzz tests. Add an optional `SquishlingJSONSchema` package only if raw-schema demand appears. |
| Q-6 | How faithfully can a strict JSON Schema become a `DynamicGenerationSchema`, and can a `@Generable` type's schema bridge into `SquishSchemaType`? Are the framework's error cases and availability names as assumed? | Spike on a device. Ship the adapter with a documented supported subset and loud, path-naming refusals, and defer the `@Generable` bridge. |
| Q-7 | Separate packages versus SwiftPM package traits for the optional integrations. | Separate packages now (traits need Swift 6.1 and are young). Reconsider when traits are widespread. |
| Q-8 | Should `@SquishResult(codingKeys: true)` also emit `CodingKeys` with wire names so a type's app JSON and wire JSON agree? | Not in Core. If asked, add it as an opt-in so the default never touches the user's `Codable`. |
| Q-9 | Should a unit take its runtime by constructor injection instead of a task-local and a default? | Keep the task-local plus default: a generated initializer would fight the memberwise one. Revisit with Vapor and Hummingbird users. |
| Q-10 | Make `Handoff` `~Escapable` once lifetime dependence is stable, for a compile-time "only beneath a squished method". | Yes when it ships. The runtime check stays as the floor. |
| Q-11 | Is there a Swift Coolhand client, for an outer-loop agent package? | Unknown. The protocols exist now, and the package ships only if a client does. |
| Q-12 | Should a Windows CI job and `SquishlingUnitsPlugin` be Core? | Both Extended: Linux and Apple first, and the plugin only after the explicit-list `verify` proves too clumsy. |
