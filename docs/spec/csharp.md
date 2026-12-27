# Squishling for C# (.NET): implementation spec

The C# implementation of [Squishling](../../README.md). It is written against the [Ruby reference](ruby-reference.md) and follows the
[translation guide](translation-guide.md). Feature IDs are `F-AREA-NN`; invariants are `INV-NN`. Every snippet is
**illustrative**: package ids, namespaces, and diagnostic ids (`SQZ####`) are TBD, and no library code exists yet.

Priority when goals conflict: faithful to the invariants > native to C#/.NET > lean > the rest.

## 1. Design goals and idioms

| Goal | What it means in C# |
|---|---|
| Native | A `partial` class, attributes, records, enums, nullable reference types (NRT), `async`/`await`, `CancellationToken`, `IServiceCollection`. No Ruby-shaped DSL in strings or lambdas where an attribute or a type works. |
| One atomic unit | One `partial` class holds the purpose, the result type, the routing, the policy, and the code (section 2). |
| Readable | Declarations are attributes; behavior is ordinary methods you can click into. The schema is a record you can read. No runtime magic hides the unit. |
| .NET ecosystem | DI (`AddSquishling`), `ILogger` (bridge), `ActivitySource`/`Meter` (in-box, so OpenTelemetry works with no package), options binding from `IConfiguration`, keyed services, Native AOT and trimming. |
| Lean | **Zero required NuGet runtime dependencies.** The core uses only the BCL (section 13). |
| Faithful | Every `INV-xx` holds (section 14). Where C#'s type system can enforce a rule at build time, it does, and `Verify()` still exists for dynamic cases. |

Idioms adopted, each with the reason:

- **Source generators over reflection.** Native AOT and trimming break reflection. An incremental Roslyn generator
  completes `partial` methods, emits the schema, the JSON writers and readers, and the unit's `Definition`.
  A reflection path exists only for the fluent builder and is annotated `[RequiresUnreferencedCode]`.
- **Types are the schema (P4).** Records, enums, NRT annotations, `System.ComponentModel` attributes.
- **No ambient `squish!` (P5).** Handoff is a `Handoff<T>` parameter. The Ruby callable-with-keywords idiom becomes
  methods whose parameters are matched to the inputs **by name and type**.
- **Async only.** A call is I/O, so the entry point is `Task<T>` (or `ValueTask<T>`). There is no sync entry point
  (deviation D-1). Every call takes a `CancellationToken`.
- **Exceptions, not results (P7).** A `Result<T,E>` style is not offered. The exception tree mirrors the taxonomy.
- **Naming.** .NET casing and the `Async` suffix in source. Wire names stay the declared `snake_case` (P11), through one
  naming policy (section 5.7). Brand words stay: Squishling, Squish, Squawk, Harness, Apprentice, Experiment, Escalation.

## 2. The atomic unit

**Decision: a `partial` class whose entry points are bodyless `partial` methods marked `[Squish]`.** Policy is
attributes on the class and method. Behavior hooks are ordinary methods marked with small attributes
(`[SquishImpl]`, `[SquishWhen]`, `[SquishValidate]`, `[SquishFallback]`). An incremental source generator completes
the partial methods.

Rationale, against the test "can one reader see the purpose, the schema, when the LLM is used, and what happens on
failure, in one place":

| Question | Where the reader looks |
|---|---|
| Purpose | the `[Squish("...")]` argument |
| Schema | the method's return type `T` (a record, one click away) |
| When the LLM is used | no `[SquishImpl]` means always; `[SquishWhen]` narrows it; `Handoff<T>` gives up mid-method |
| What happens on failure | `[SquishFallback]`, plus the exception types in the signature docs |
| Policy | `[Squishling]`, `[Step]`, `[Param]`, `[Cache]`, `[Harness]`, `[Squawk]` on the class |

**Why the implementation is a separate method, not the partial's own body.** A partial method has one defining and one
implementing declaration. The generator must own the implementing one, because it is the routing wrapper (predicate,
validation of the return, fallback, metadata). The [hardened path](../routing.md#hardening-a-path)'s code therefore lives in a sibling method marked
`[SquishImpl]`. This is what makes Stage A to Stage B **purely additive** (P6): the Stage A declaration is never edited.
The alternatives and why they lost:

| Alternative | Rejected because |
|---|---|
| The user writes the partial's body and calls `Squish.Llm(...)` inside it | Routing, validation, and `[SquishWhen]` would move into user code. The Stage A to B diff edits the declaration, and "no body means LLM" is lost (P6, F-ROUTE-02). |
| `[Squish(Impl = nameof(Routine), When = nameof(NeedsModel), ...)]` | Every hardening step edits the one declaration line. It is less additive and the attribute grows unreadable. |
| Interface plus proxy (Castle, `DispatchProxy`) | Reflection and runtime codegen. Not AOT-safe. |
| C# interceptors | Experimental, and call-site based. A unit has to work when called through DI and interfaces. |

**Pairing rule.** The marker attributes take an optional `nameof(...)` target. With exactly one `[Squish]` method in
the class, the target is inferred. With several, it is required (diagnostic `SQZ0007`).

**The unit's three layers.**

```csharp
// Policy and result type: one declaration (Stage A is only this).
// [Squishling] is optional if nothing is shared.
[Squishling]
[Step("claude-haiku-4-5", Attempts = 2)]
public sealed partial class TicketTriager
{
    [Squish("Assign a priority and a team to a support ticket.")]
    public partial Task<Triage> TriageAsync(string ticketText, CancellationToken ct = default);
}
```

**Shared policy (the construct Ruby gets from a base class or the global config).** An `abstract partial` base class
carrying `[Squishling]`, `[Step]`, `[Param]`, `[Squawk]` attributes. Subclasses inherit them and override per the layering
rules (F-LAYER). Cross-unit defaults live in `SquishlingOptions` (the global level). `virtual` partial methods are
supported, and `base.X(...)` is `super` (one call, section 8.3).

```csharp
[Squishling(MaxTotalOutputTokens = 50_000)]
[Step("claude-sonnet-5-5")]
[Squawk(nameof(Report), On = SquawkOn.Rejections | SquawkOn.Final)]
public abstract partial class SupportUnit
{
    // Forward the report to your own sink.
    protected ValueTask Report(SquawkReport r) => ValueTask.CompletedTask;
}
```

**Instance state for `squish_context` (F-DECL-06, INV-16).** Explicit and named: `[SquishContext]` on a property or
field. The generator reads the named members only and never enumerates fields. The wire key is the member's
`snake_case` name (`CustomerTier` becomes `customer_tier`) unless `[Wire]` says otherwise. Each value must be plain data
(section 9) and is read on the caller's thread when the call starts.

```csharp
[SquishContext]
public string CustomerTier { get; }
```

**Getting the runtime.** The generated code reaches the engine (`ISquishRuntime`: adapters, config, rotation counts)
in this order:

1. A runtime attached to the instance (`unit.With(runtime)`, or the one `AddSquished<T>()` attaches when DI builds the unit).
2. The ambient `SquishRuntime.Current` (an `AsyncLocal` scope: `using IDisposable scope = SquishRuntime.Use(rt)`; the test helpers use it).
3. `SquishRuntime.Default`, set once at startup by `AddSquishling` (or `SquishRuntime.SetDefault`). It can be set once.

With none of them, the call raises `SquishConfigurationException`. So `new TicketTriager(...)` works in a script, and DI works
without constructor changes to the unit. (Open question Q-1 covers requiring constructor injection instead.)

**Every front end lowers to one `Definition` (P3).** Attributes and the generator, and the fluent builder
(section 7.5), both produce an immutable `SquishDefinition<TInputs, TResult>` (the Definition IR of the translation guide,
section 4). The engine (routing, escalation, validation, budgets) only sees the Definition and `Layers.Overlay`
implements F-LAYER once.

## 3. Canonical example

The reference scenario (section 2 of the reference), Stages A and B and the handoff variant.

### Stage A: zero code

```csharp
using System.ComponentModel;
using Squishling;

namespace Support;

// Wire values: "low" | "medium" | "high".
public enum Priority
{
    Low,
    Medium,
    High,
}

public sealed record Triage(
    Priority Priority,
    string Team,
    // string? makes the value nullable; the key is still required.
    [property: Description("Anything unusual, or null.")] string? Note);

[Squishling(MaxTotalOutputTokens = 25_000)]
[Step("claude-haiku-4-5", Attempts = 2)]
[Step("claude-sonnet-5-5")]
[Param("temperature", 0)]
public sealed partial class TicketTriager(string customerTier)
{
    [SquishContext]
    public string CustomerTier { get; } = customerTier;

    [Squish("Assign a priority and a team to a support ticket.")]
    public partial Task<Triage> TriageAsync(string ticketText, CancellationToken ct = default);

    // Runs on schema-valid LLM output only.
    [SquishValidate]
    private Check EnterpriseNeverLow(Triage result) =>
        CustomerTier == "enterprise" && result.Priority == Priority.Low
            ? "enterprise tickets are never low"
            : Check.Ok;

    // Absorbs InvalidOutputException and LlmException. Declare a SquishlingException
    // parameter to inspect the error; the engine fills it by type.
    [SquishFallback]
    private static Triage Fallback() => new(Priority.Medium, "support", null);
}
```

```csharp
// Inside an async method that has a CancellationToken named ct.
var triager = new TicketTriager("enterprise");
Triage triage = await triager.TriageAsync("Checkout is down", ct);
Console.WriteLine(triage.Priority); // High

// The P12 sibling returns the same value with its metadata.
Squished<Triage> detailed = await triager.TriageDetailedAsync("Checkout is down", ct);
Console.WriteLine(detailed.IsSquished); // True
```

### Stage B: hardened (additive)

Nothing above changes. Only the lines marked `added` are new, and callers do not change:

```csharp
using System.ComponentModel;
using System.Text.RegularExpressions; // added
using Squishling;

namespace Support;

// ... Priority and Triage are unchanged ...

[Squishling(MaxTotalOutputTokens = 25_000)]
[Step("claude-haiku-4-5", Attempts = 2)]
[Step("claude-sonnet-5-5")]
[Param("temperature", 0)]
public sealed partial class TicketTriager(string customerTier)
{
    // ... the Stage A members are unchanged ...

    // added
    [GeneratedRegex("password reset|invoice copy", RegexOptions.IgnoreCase)]
    private static partial Regex Routine();

    // added: decided BEFORE the implementation runs
    [SquishWhen]
    private static bool NeedsModel(string ticketText) => !Routine().IsMatch(ticketText);

    // added: the hardened path
    [SquishImpl]
    private static Triage TriageRoutine() => new(Priority.Low, "support", null);
}
```

Both paths return `Triage`. A hand-built value is round-tripped through the schema (INV-04, section 5.9). So
`TriageRoutine` returning a `Team` that violates a `[MinLength]` fails with `InvalidOutputException` rather than slipping
through.

### Handoff variant (`squish!`)

```csharp
public sealed record InvoiceData(string InvoiceNumber, decimal Total);

[Step("claude-sonnet-5-5")]
public sealed partial class InvoiceReader
{
    [Squish("Extract the invoice number and total from a vendor document.")]
    public partial Task<InvoiceData> ReadAsync(string vendor, string document, CancellationToken ct = default);

    [SquishImpl]
    private static async Task<InvoiceData> ParseAsync(string vendor, string document, Handoff<InvoiceData> handoff)
    {
        try
        {
            VendorInvoice invoice = VendorFormats.For(vendor).Parse(document);
            return new InvoiceData(invoice.Number, invoice.Total);
        }
        catch (ParseException e)
        {
            return await handoff.SquishAsync(new()
            {
                AppendToPurpose = ["The parser failed; the error is in the context."],
                // An exception is sent as class and message only.
                Context = { ["parse_error"] = e },
            });
        }
    }
}
```

The declarative form of the same try/catch (F-ROUTE-04, Extended) is
`[SquishRescue(typeof(ParseException), As = "parse_error")]` on the class, with the implementation reduced to the happy path.

## 4. Feature mapping table

Tiers in this implementation: **Core** (first release), **Extended** (specified, shipped later), **Reshaped** (kept, the form
changed; the reason is in the notes), **Not implemented** (with the reason). "Extended" is Extended. Section numbers point to this document.

### Declaration (F-DECL)

| ID | C# form | Tier | Notes |
|---|---|---|---|
| F-DECL-01 | `partial` class with `[Squish]` partial methods (section 2) | Core | The unit. |
| F-DECL-02 | `[Squish("purpose")]`; callable form: `[SquishPurpose]` on an instance method returning `string` | Core | Raw string literals for long text. A doc comment is never the purpose (tooling strips it). |
| F-DECL-03 | The return type `T` of `Task<T>`. Prebuilt: any `T` with a `[SquishSchema]` type. Raw JSON Schema: `[SquishSchemaJson("...")]` with a `JsonObject` return | Core (records), Extended (raw) | See section 5. |
| F-DECL-04 | Entry points are named methods; there is no default `call` and no `Klass.call` shorthand | Core, reshaped | C# has no default-method convention, and a static and an instance method can't share a signature. DI resolves the instance. |
| F-DECL-05 | Several `[Squish]` methods in one class, each with its own purpose, result, and marker methods, paired by `nameof` | Core (purpose, steps, params, when, validate, fallback), Extended (the rest) | `[Squish(Harness = ..., Cache = ..., ...)]` named arguments plus method-level `[Step]`/`[Param]` override the class. |
| F-DECL-06 | `[SquishContext]` on a property or field | Core | Named members only (INV-16). |
| F-DECL-07 | `[Squishling(...)]`, `[Step]`, `[Param]`, `[Cache]`, `[Harness]`, `[Squawk]`, `[Apprentice]` on the class | Core (model, steps, params, budgets), Extended (the rest) | Attribute arguments must be constants, so callables are `nameof(...)` references. |
| F-DECL-08 | `abstract partial` base classes and `virtual`/`override` partial methods | Core | `base.X()` is `super`: one call. |
| F-DECL-09 | `[AppendToPurpose("...")]` (repeatable) or on an instance method returning `string`; `[AppendToPurpose(Inherit = false)]` drops inherited sections | Extended | Added down the chain: class, subclass, method, `Handoff`. |
| F-DECL-10 | `[AppendToPurpose(SourceOf = typeof(VendorFormats))]`, embedded by the generator at build time from the syntax tree | Extended | Concept kept; the Prism mechanism is replaced by Roslyn. No runtime parser. |
| F-DECL-11 | Return `T` from `[SquishImpl]` (or `JsonObject` as a loose map, Extended). The generator round-trips it through the schema | Core | There is no `result(...)` helper: constructing the record is the form. |
| F-DECL-12 | Not implemented as a mechanism | Ruby-only | The compiler rejects duplicate members. `SQZ0013` rejects a unit that would hide an inherited member (INV-19). |

### Routing (F-ROUTE)

| ID | C# form | Tier | Notes |
|---|---|---|---|
| F-ROUTE-01 | `[SquishWhen] bool NeedsModel(string ticketText)` | Core | Parameters are matched to the raw inputs by name and type (any subset). Called before the implementation. |
| F-ROUTE-02 | No `[SquishImpl]` method. The generator emits the LLM-only body | Core, reshaped | A bodyless partial is the native "no implementation". `throw new NotImplementedException()` is **not** a route trigger: it propagates as the user's own exception (deviation D-2). |
| F-ROUTE-03 | `Handoff<T>` parameter on the `[SquishImpl]` method; `await handoff.SquishAsync(options)` | Core | Scope enforced by the type: the handle exists only inside the implementation, and a captured one throws after the method returns. |
| F-ROUTE-04 | `[SquishRescue(typeof(E), As = "name")]`, repeatable on class or method | Extended | First match wins, subclass before parent. `SquishlingException`, `OperationCanceledException`, and `NotImplementedException` types are refused (`SQZ0009`, and at runtime for the builder). |
| F-ROUTE-05 | `AsyncLocal<RoutingFrame>` (section 8.3) | Core | Calls from the unit's own `[SquishWhen]`, `[SquishFallback]`, or purpose methods run the implementation. |
| F-ROUTE-06 | Generated routing wrapper round-trips every hardened return | Core | Section 5.9. |
| F-ROUTE-07 | `Squished<T>.IsSquished` from the `…DetailedAsync` sibling | Core | P12. |
| F-ROUTE-08 | Stage A to Stage B is additive (section 3) | Core | Analyzer `SQZ1001` (info) points at a unit with no `[SquishImpl]` as a hardening candidate. |

### Layering (F-LAYER)

| ID | C# form | Tier | Notes |
|---|---|---|---|
| F-LAYER-01 | `Layers.Overlay` replaces `Model`/`[Step]` sets whole. `Model =` plus `[Step]` at one level is `SQZ0004` and `SquishConfigurationException` | Core | A list is never accepted as `Model`: the type is `string`. |
| F-LAYER-02 | `[Param]` merges key by key. `[Param("k", null)]` unsets an inherited key | Core | Reserved keys: `SQZ0005`, and at runtime (INV-18). |
| F-LAYER-03 | A provider is attached to the model at the same level | Extended | `Provider =` without a model at that level: `SQZ0006`. |
| F-LAYER-04 | One resolver per setting: harness and cache first-declared-wins; budgets limit by limit (`SquishDefaults.Unlimited` lifts one); squawk and squawk_on separately | Core / Extended | |
| F-LAYER-05 | `HandoffOptions` simply has no member for the schema, `[SquishWhen]`, `[SquishFallback]`, `[SquishValidate]`, or sanitizers | Core | The contract is enforced by the type. |
| F-LAYER-06 | Inheritance list: the generator walks the base chain and applies `Overlay` | Core | `[AppendToPurpose]` sections accumulate. |

### Models and escalation (F-MODEL)

| ID | C# form | Tier | Notes |
|---|---|---|---|
| F-MODEL-01 | `Model = "x"` (one attempt) or repeated `[Step]` | Core | No retry count anywhere (INV-06). |
| F-MODEL-02 | `[Step("m", Attempts = 2)]` | Core | Default 1. |
| F-MODEL-03 | `Priority = 1` on a step | Extended | All steps or none (`SQZ0008`). `order:` is not carried over: it was already deprecated. |
| F-MODEL-04 | `Rotate = false` on a step; counters in the runtime | Extended | `ConcurrentDictionary<string, long>` plus `Interlocked`, keyed by label. Per runtime instance. |
| F-MODEL-05 | `IncludeWhen = nameof(Method)` (a `bool` method of the inputs) | Extended | Applied before rotation. An empty call raises `SquishConfigurationException`. |
| F-MODEL-06 | `Provider = "..."` | Extended | Meaning is the adapter's. |
| F-MODEL-07 | `Adapter = "name"` | Extended | Unknown name: `SquishConfigurationException` when the call starts. |
| F-MODEL-08 | `[Param]` on the class or method; `Params` on a `Step` | Core | Values are constants, or a `JsonNode` in the builder. |
| F-MODEL-09 | `Cache = CacheMode.System` (default) / `Request` / `Off`, or `[Cache(...)]` with `Scope` | Extended | Replaces the level's value. |
| F-MODEL-10 | `ForwardRejected = false` | Extended | The 4,000-character cap is `Invoker.MaxForwardedChars`. |
| F-MODEL-11 | `RetryTemperature = 0.2` | Extended | |
| F-MODEL-12 | Engine behavior, tested by the shared conformance suite | Core | Same chat across a step's attempts. A repeated reply or a `RateLimitException` skips the step's remaining attempts. |
| F-MODEL-13 | `SquishlingOptions.DefaultSteps` / `DefaultModel` (setting one clears the other), then the adapter default | Core | |

### Harnesses (F-HARN)

| ID | C# form | Tier | Notes |
|---|---|---|---|
| F-HARN-01 | `HarnessKind.Escalation` (default) | Core | |
| F-HARN-02 | `[Harness(HarnessKind.Squishsum)]` | Extended | Two concurrent requests via `Task.WhenAll`. Only the requests run concurrently (section 8.4). |
| F-HARN-03 | `[Harness(HarnessKind.JudgedSquishsum, Judge = "model", JudgeInstructions = "...")]` | Extended | The judge sees the full input and both candidates, uncapped (documented, as in Ruby). |
| F-HARN-04 | `JudgeType = JudgeType.Judgment`, `MinConfidence = 0.8` | Extended | Needs an adapter whose `SupportsJudgments` is true. |
| F-HARN-05 | `Compare = nameof(Method)`: `bool Same(Triage a, Triage b, string ticketText)` | Extended | |
| F-HARN-06 | `ISquishHarness<TOptions>` with `RunAsync(ISquishRun run, TOptions o, CancellationToken)` | Extended | `ISquishRun` exposes `Receiver`, `Inputs`, `Label`, `Steps`, `Stages`, `Stage`, `EscalateAsync`, `SamplesAsync`, `JudgeAsync`, `Agree`, `Log`. It returns a `Produced<T>` whose constructor is `internal`, so a harness can't return an unvalidated value (INV-23). |
| F-HARN-07 | `HarnessRegistry` (lock-guarded). `AddSquishHarness<T>("name")` in DI | Extended | Built-in names can't be replaced. |
| F-HARN-08 | Only `InvalidOutputException` (and subclasses) and `LlmException` leave a harness | Core | |

### Schema (F-SCHEMA)

| ID | C# form | Tier | Notes |
|---|---|---|---|
| F-SCHEMA-01 | `string`, `int`/`long`, `double`/`decimal`, `bool`, `IReadOnlyList<T>`, record, `ValueTuple`, enum. Constraints from `System.ComponentModel.DataAnnotations` attributes | Core | Section 5. |
| F-SCHEMA-02 | Always strict. There is no `strict` switch to turn off | Core | A raw schema that isn't strict is `SquishConfigurationException` naming JSON paths (INV-01). |
| F-SCHEMA-03 | `T?` (NRT or `Nullable<T>`) becomes `anyOf [T, null]`, key still required | Core | Section 5.2. |
| F-SCHEMA-04 | Immutable `record`; union as an abstract record hierarchy | Core | Deviation D-4: a multi-branch union is typed, not a plain hash, and carries a `type` discriminator (F-SCHEMA-12). Metadata via `Squished<T>`. |
| F-SCHEMA-05 | Two members with one wire name, or a wire name that is empty, is `SQZ0012` | Core (concept) | The Ruby member-name list is Ruby-only. The compiler already guards C# member clashes. |
| F-SCHEMA-06 | Generated reader coerces integral JSON numbers (`3.0`, `1e3`) to `int`/`long` and checks range | Core | `3.5` is invalid. `double`/`decimal` keep the number. |
| F-SCHEMA-07 | `[Description("...")]` (`System.ComponentModel`) | Core | Sent as guidance, never enforced. |
| F-SCHEMA-08 | `[SquishGiven(...)]` and `[SquishDependent(...)]` on the result type | Extended | Local-only: removed before the schema reaches an adapter. |
| F-SCHEMA-09 | `[RegularExpression]`, checked against the ECMA-262 subset at build time (`SQZ0003`) and at schema build | Core | Section 5.8. |
| F-SCHEMA-10 | `[SquishSchemaJson]` with a `JsonObject` result | Extended | Local `$ref` only. Only the supported keyword set (section 13.3) is accepted. Deviation D-3. |
| F-SCHEMA-11 | See F-VALID-02 | Core | |
| F-SCHEMA-12 | `[JsonPolymorphic(TypeDiscriminatorPropertyName = "type")]`: every branch carries a required one-value `type` enum; value = `[JsonDerivedType]`'s discriminator, else the snake_case type name | Core | The name must be `type` (`SQZ0016`). A branch member with wire name `type` is a `SquishConfigurationException`. Values must be distinct. |
| F-SCHEMA-13 | A union, scalar, or array return is wrapped as `{"value": …}` by the engine and unwrapped after validation | Core | The adapter always receives an object root (section 5.6). Error paths are relative to the declared schema. |

### Validation (F-VALID)

| ID | C# form | Tier | Notes |
|---|---|---|---|
| F-VALID-01 | `[SquishValidate] Check M(Triage result, <inputs by name>)` | Core | `Check` converts implicitly from `string?`, `string[]`, and `bool` (false is a generic message). `Check.Ok` accepts. Runs on schema-valid LLM output only. |
| F-VALID-02 | `[SquishCheck(nameof(Triage.Team), Description = "...")] Check TeamExists(string team, <inputs>)` | Core | The first parameter is the field's value. Runs before `[SquishValidate]`; a null optional field is skipped. All failing fields are reported together, prefixed with the field's wire name. |
| F-VALID-03 | `Check` messages are tagged `ErrorSource.Validator` and never `ModelDerived` | Core | |
| F-VALID-04 | User code is invoked directly; there is no catch-and-wrap | Core | INV-08. |

### Failures (F-FAIL)

| ID | C# form | Tier | Notes |
|---|---|---|---|
| F-FAIL-01 | The `SquishlingException` tree (section 8.1) | Core | |
| F-FAIL-02 | The adapter retries transport failures; the engine moves to the next attempt in a fresh chat | Core | |
| F-FAIL-03 | `RateLimitException` skips the step's remaining attempts. `RetryAfter` is a `TimeSpan?`; the engine never sleeps | Core | A sample rethrows at once. A judge skips to its next judge step, and rethrows only when there is none. |
| F-FAIL-04 | `SquishConfigurationException` from the adapter ends the call | Core | Never escalated; never given to `[SquishFallback]`. |
| F-FAIL-05 | `RequestRejectedException` with `ProviderStatus` and `ProviderCode` (plain tokens only) | Core | An overlong prompt is an `LlmException`. |
| F-FAIL-06 | Empty or null reply, bad JSON, schema mismatch, failing validator: next attempt, then `InvalidOutputException` | Core | A reply in a ```` ```json ```` fence is accepted. |
| F-FAIL-07 | `[SquishFallback] T M(SquishlingException error, <inputs>)` | Core | The error is an `InvalidOutputException` or an `LlmException` (match with `is`). Return is round-tripped, `IsSquished` false. `Handoff` is not a parameter, so it can't call `squish!`. |
| F-FAIL-08 | Budget checked before each request with `Interlocked` tallies | Core | `BudgetExhaustedException`. |
| F-FAIL-09 | Messages carry parse positions and JSON paths, never the response | Core | At most 20 listed. |
| F-FAIL-10 | `InvalidOutputException.ErrorDetails` with `ErrorSource` | Core | |
| F-FAIL-11 | `InnerException` is set only by adapters, as a `ProviderFailure` stand-in | Core | `KeepOriginalCause = true` opts in to the original. |
| F-FAIL-12 | `FinishReason` enum; `IsTruncated` | Core | |
| F-FAIL-13 | `DisagreementException.Candidates` (typed `IReadOnlyList<T>`, as `object`) | Extended | |

### Inputs (F-INPUT)

| ID | C# form | Tier | Notes |
|---|---|---|---|
| F-INPUT-01 | Arguments are the method's parameters, serialized by generated writers under `"arguments"` (section 9) | Core | `to_squishling` becomes `ISquishData`. |
| F-INPUT-02 | `PayloadPipeline`: normalize, sanitize, serialize. Built on the caller's thread | Core (normalize, serialize), Extended (sanitize) | |
| F-INPUT-03 | `[SquishSanitize] JsonNode? Redact(JsonNode node, string path, Reject reject)` and `SquishlingOptions.Sanitizer` | Extended | Data nodes only, never keys. Config, then base to derived classes, then method. |
| F-INPUT-04 | `SquishImage`, `SquishDocument`, `SquishFile.From*`; BCL `FileInfo`, `Stream` recognized | Extended | No reflection duck-typing: ASP.NET `IFormFile` goes through an optional package (section 9). |
| F-INPUT-05 | `SquishlingOptions.MaxFiles` (20), `MaxFileBytes` (20 MB), `MaxTotalFileBytes` (100 MB) | Extended | |
| F-INPUT-06 | Only named parameters, `[SquishContext]` members, `HandoffOptions.Context`, and `SourceOf` leave | Core | |

### Observability (F-OBS)

| ID | C# form | Tier | Notes |
|---|---|---|---|
| F-OBS-01 | `[Squawk(nameof(Report))] ValueTask Report(SquawkReport r)`; also `SquishlingOptions.Squawk` | Core | Runs inline on the caller's context. Its exceptions propagate. |
| F-OBS-02 | `SquawkOn` flags enum: `All`, `Rejections`, `Retries`, `Final` | Core | |
| F-OBS-03 | One final report for a budget or disagreement stop | Core | INV-13. |
| F-OBS-04 | `CallId` (UUID); `SquishCallId.With("id")` scope; `[Squish(CallId = nameof(ticketId))]` names an input | Core (generated), Extended (supplied) | |
| F-OBS-05 | `IOuterLoopAgent` plus optional narrow interfaces | Extended | Section 10.3. |
| F-OBS-06 | `ISquishLog` (bridged to `ILogger`) | Core | Section 10.1. |
| F-OBS-07 | `Usage` record | Core | |

### Apprentice, experiments, adapters, config, testing, verification

| ID | C# form | Tier | Notes |
|---|---|---|---|
| F-APPR-01 | `[Apprentice(When = nameof(M), Compare = nameof(M), Key = nameof(M), Report = nameof(M), Goal = "...")]` | Extended | Section 10.4. |
| F-APPR-02 | `ApprenticeOutcome` enum | Extended | |
| F-APPR-03 | `ApprenticeRunner.Inline` / `.Background(size, maxQueue)` (`Channel<T>`-based) / a delegate; `await Apprentice.DrainAsync()` | Extended | Inputs and the hardened result are deep-copied for a background runner. |
| F-APPR-04 | `runtime.RecordOutcome(new Outcome { ... })` | Extended | |
| F-EXP-01 | A `static` method marked `[SquishExperiment]` returning an `ExperimentDefinition` built with `Experiment.On(...)` | Extended | Section 10.4. One challenger. Exclusive with `[Apprentice]` (`SQZ0011`). |
| F-EXP-02 | `ExperimentAssignment`: SHA-256 of key and unit into 10,000 buckets | Extended | Bucket hash and fingerprint digest are defined in the reference (F-EXP-02). Callables fingerprint by definition site, which is implementation-local. |
| F-EXP-03 | Challenger members of the builder | Extended | No members exist for fields, validators, fallback, predicate, or sanitizers. |
| F-EXP-04 | Revert on `InvalidOutputException`, `LlmException`, `RevertOn<T>()` | Extended | |
| F-EXP-05 | Window, `IExperimentLifecycle`, `SquishlingOptions.ExperimentsEnabled` | Extended | |
| F-ADAPT-01 | `ISquishAdapter` (section 11.1) | Core | |
| F-ADAPT-02 | `AdapterBase.HttpFailure(...)` and `ContextLength(...)` | Core | |
| F-ADAPT-03 | `AdapterRegistry.Register(name, factory)`; keyed DI services | Core | One registry for built-in and custom. |
| F-ADAPT-04 | `SquishlingOptions.AdapterCandidates` | Extended | |
| F-ADAPT-05 | `SQUISHLING_ADAPTER` read at resolution | Extended | |
| F-ADAPT-06 | `Secret` (section 10.5) | Core | |
| F-ADAPT-07 | `OpenAICompatibleAdapter` in the core assembly, on `HttpClient` only | Core | The only provider adapter in the initial scope, built and maintained with the implementation. In core, not a separate package: it adds no dependency (the guide's adapter policy, section 7). |
| F-ADAPT-08 | An ecosystem adapter over `Microsoft.Extensions.AI` `IChatClient`, as a separate optional package | Extended | Later, on demand, no commitment: not in the initial scope and not planned for the first release (section 13.6). |
| F-CONF-01 | `SquishlingOptions` (frozen after the runtime is built); `AddSquishling(o => ...)`; binds from `IConfiguration` | Core (basic), Extended (rest) | |
| F-CONF-02 | `ApprenticeEnabled`, `ExperimentsEnabled` | Extended | |
| F-TEST-01 | `FakeAdapter : ISquishAdapter` with a script DSL | Core | Section 11. |
| F-TEST-02 | `Fail.ServerError()`, `.Overloaded()`, `.Timeout()`, `.ContextLength()`, `.RateLimit(retryAfter)`, `.BadRequest()`, `.Unauthorized()`, `.Forbidden()` | Core | |
| F-TEST-03 | `FakeAdapter.Requests`, `.Conversations`, `.RequestsFor(...)` | Core | |
| F-TEST-04 | `SquishTesting.AssertNoLlmCall`, `AssertLlmCalls`, `ForbidProviderCalls()` | Core | |
| F-TEST-05 | `SquishTesting.Result<T>(...)`, `SquishTesting.Error.*` | Core | |
| F-TEST-06 | `SquishUnit.Describe<T>()`: `Validate`, `FallbackFor`, `Preview`, `ValidReplyFor`, `InvalidReplyFor` | Core | |
| F-TEST-07 | `WithApprentice`, `CaptureApprentice`, `WithChallenger`, `WithChampion`, `Script.Apprentice`, `Step(arm:)` | Extended | |
| F-VERIFY-01 | `runtime.Verify()` / `VerifyOrThrow()` / `SquishRegistry.Units`, plus build-time diagnostics (section 12) | Core | |
| F-VERIFY-02 | `AddSquishling().ValidateOnStart()`, `dotnet build` diagnostics, `SquishTesting.AssertValid(runtime)` | Core | |
| F-CONC-01 | `AsyncLocal` routing state; callbacks on the orchestrating context (section 8.4) | Core (rule), Extended (samples) | |

## 5. Schema and typed results

The result type is the single source of the strict schema (P4). The generator reads the type's symbol and emits, per
type, a `SquishType<T>`: the schema as a constant, a `Write(Utf8JsonWriter, T)`, and a `Read(in JsonElement, ...)` that
materializes the record. No reflection and no `System.Text.Json` source-generation context is needed, because a source
generator can't consume another generator's output.

### 5.1 Type mapping

| C# type | JSON Schema | Notes |
|---|---|---|
| `string` | `{"type":"string"}` | |
| `bool` | `boolean` | |
| `byte`/`short`/`int`/`long` (and unsigned) | `integer` | F-SCHEMA-06 coercion; range-checked on read. |
| `float`/`double`/`decimal` | `number` | |
| `enum` | `{"type":"string","enum":[...]}` | Wire names per 5.7. `[Flags]` enums are refused. |
| `DateTimeOffset`, `DateOnly`, `TimeOnly`, `Guid`, `Uri` | `string` with `format` (`date-time`, `date`, `time`, `uuid`, `uri`) | The in-house validator checks these formats. `DateTime` is refused (kind is ambiguous): `SQZ0002`. |
| `T[]`, `List<T>`, `IReadOnlyList<T>`, `ImmutableArray<T>` | `array` with `items` | |
| `ValueTuple<...>` (up to 7) | `array` with `prefixItems`, `items: false` | The open-ended `of:` rest of Ruby is not offered (D-5). |
| `record` / `record struct` / class with a primary or single public constructor | `object` | All properties required, `additionalProperties: false`. |
| `abstract record` plus `[JsonPolymorphic]`/`[JsonDerivedType]` | `anyOf` of branch objects | Section 5.4. |

**Refused (build error `SQZ0002`, and `SquishConfigurationException` from the builder).** Each is something the type
system can express that INV-01 forbids or a provider can't take in strict mode:

- `Dictionary<,>`, `IDictionary`, `JsonObject`/`JsonNode`/`object`/`dynamic` members: an open map has no closed `properties`.
  Model it as a list of key/value records. (Only the explicit raw-schema path, F-SCHEMA-10, takes a `JsonObject`.)
- Oblivious nullability (`#nullable disable`): there is no annotation to read.
- `HashSet<T>`/`ISet<T>` in a result: no `uniqueItems` in strict mode. Use a list. (As an *input*, a set is sent as an array.)
- `[Flags]` enums, `DateTime`, `char`, `Half`, `nint`, pointers, delegates, `Task` members.
- A class with no usable constructor binding (a mutable bag with only a parameterless constructor and `set` accessors): use a record.
- Members with `[JsonConverter]`: the generator ignores custom converters, so they are refused rather than silently disagreeing with the schema.

### 5.2 Nullability and optionality

C# collapses Ruby's `optional` into the nullable annotation, and so does the schema (F-SCHEMA-03):

```csharp
public sealed record Triage(Priority Priority, string Team, string? Note);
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

`string? Note` makes the key required with a nullable value. A non-nullable `string Team` cannot be `null`: the reader
rejects it and the record's NRT contract is never violated by a reply. There is no "key may be absent": strict mode
forbids it. A constructor default value (`string? Note = null`) is ignored for schema purposes and does not make the key optional (`SQZ0014` warns).

### 5.3 Nesting, arrays, recursion

Nested records become inline objects, or `$ref` into `$defs` when a type is used more than once or is recursive.
Every `$defs` target is strict.

```csharp
// Recursive.
public sealed record Category(string Name, IReadOnlyList<Category> Children);

// Recursive, with a nullable terminating path.
public sealed record Chain(string Label, Chain? Next);
```

The schema is `{"$ref":"#/$defs/Category","$defs":{"Category":{...,"properties":{"children":{"type":"array","items":{"$ref":"#/$defs/Category"}}}}}}`
and a `$ref` target keeps `additionalProperties: false`. The generator detects cycles through the type graph, including
mutual recursion. The reader is recursive with a depth guard (`JsonDocumentOptions.MaxDepth` = 100, matching the input limit), and
deeper replies are invalid output at a path. A recursive type with no terminating nullable or empty-array path is warned
(`SQZ0015`): a model could never satisfy it.

### 5.4 Unions

C#'s native tagged-union form is an abstract record hierarchy. The implementation **reads System.Text.Json's polymorphism
attributes** rather than inventing its own, so one declaration serves the app's JSON and the schema:

```csharp
[JsonPolymorphic(TypeDiscriminatorPropertyName = "type")]
[JsonDerivedType(typeof(Refund), "refund")]
[JsonDerivedType(typeof(Escalate), "escalate")]
public abstract record TicketAction;
public sealed record Refund(decimal Amount) : TicketAction;
public sealed record Escalate(string Team, string? Reason) : TicketAction;
```

Schema (F-SCHEMA-12): `anyOf` of two strict objects. Each branch has the discriminator, always named `type`, as a required property of type
`{"type":"string","enum":["refund"]}` (a one-value enum, which providers take where `const` is patchy) plus the branch's own
properties. A union as the root is wrapped by the engine (section 5.6, F-SCHEMA-13). Unions of unrelated
scalars (`string | int`) have no C# form and are not offered. A polymorphic type with no discriminator name, or one named anything but `type`, is
`SQZ0016`. Branch values must be distinct, and a branch property whose wire name is `type` is a `SquishConfigurationException` that says to rename it.

### 5.5 Descriptions and constraints

| C# attribute (BCL) | Schema |
|---|---|
| `[Description("...")]` (`System.ComponentModel`) | `description` (property, type, or enum member) |
| `[MinLength(n)]`, `[MaxLength(n)]`, `[StringLength(max, MinimumLength = n)]` | `minLength`/`maxLength` on strings, `minItems`/`maxItems` on arrays |
| `[Range(min, max)]` | `minimum`/`maximum` |
| `[RegularExpression("...")]` | `pattern` (ECMA-262 subset; 5.8) |

Attributes on positional record parameters need `[property: ...]`, as in the example. The analyzer reminds you
(`SQZ1002`, info) when an attribute lands on the parameter instead. Per-field guidance belongs in `[Description]`, not in the purpose.

### 5.6 What `T` for the method means

| Declared return | Meaning |
|---|---|
| `Task<T>` / `ValueTask<T>` with `T` a record | The object-root form. Core. |
| `Task<T>` with `T` a union, scalar, or array | Core (F-SCHEMA-13): the root is wrapped as `{"value": ...}` **by the adapter-agnostic engine** (not the adapter) and unwrapped after validation, so the wire to the provider is always an object root. Error paths are relative to the declared schema. |
| `Task<JsonObject>` with `[SquishSchemaJson]` | Extended: the raw-schema path. |

### 5.7 Wire-name policy (P11)

1. `[Wire("name")]` on a property, a record parameter, a method parameter, or an enum member wins.
2. Otherwise `[JsonPropertyName]` (and, on .NET 9+, `[JsonStringEnumMemberName]`) is honored, so DTOs shared with the app's JSON keep one name.
3. Otherwise the identifier is converted to `snake_case`: `TicketText` and `ticketText` become `ticket_text`; `HTTPStatus` becomes `http_status`; an enum member `NeedsReview` becomes `needs_review`.

The same policy names `arguments` keys (parameter names), `context` keys, enum values, and discriminator values. The
generator emits the final names into the schema and the writers, and rejects two members with one wire name (`SQZ0012`).
`JsonSerializerOptions.PropertyNamingPolicy` is never consulted: the core does not use `JsonSerializer`.

### 5.8 `pattern` is ECMA-262, not .NET

.NET `Regex` is not ECMA-262: `$` matches before a final `\n`, `.` excludes only `\n`, `\d`/`\w`/`\s` are Unicode-aware, and
`RegexOptions.ECMAScript` fixes only some of that and forbids Unicode categories, lookbehind, and more. The implementation therefore
has a small `EcmaPattern` translator, used by the generator (build time) and by the schema builder (runtime):

1. **Parse** the pattern as ECMA-262 *without the `u` flag*, restricted to a regular subset: literals, `.`, classes, `\d\w\s\D\W\S\b\B`, `\uXXXX`, `\xXX`, groups (capturing and `(?:)`), alternation, `* + ? {n,m}` with lazy variants, `^`, `$`. Anything else (lookaround, backreferences, named groups, `\p{}`) is refused with the schema path: `SQZ0003` at build time, `SquishConfigurationException` at runtime.
2. **Emit** an equivalent .NET pattern with ECMA semantics made explicit: `$` becomes `\z`, `^` stays `\A`, `.` becomes `[^\n\r\u2028\u2029]`, `\d` becomes `[0-9]`, `\w` becomes `[A-Za-z0-9_]`, and `\s` becomes ECMA's explicit set.
3. **Match** with `RegexOptions.NonBacktracking | RegexOptions.CultureInvariant`. The subset has no lookaround or backreferences, which `NonBacktracking` can't take, and the model's text can't cause catastrophic backtracking.

So `^`/`$` anchor the whole string and never a line (INV-05). The whole-string rule has a conformance case with a trailing `\n`.

### 5.9 One result type from both paths (INV-04)

The generated wrapper handles every return the same way:

```text
LLM reply text -> JsonDocument -> schema validate -> T.Read(...) -> field checks -> [SquishValidate] -> T
[SquishImpl] / [SquishFallback] T -> T.Write(...) -> schema validate -> T.Read(...) -> T (no [SquishValidate])
```

The hardened path serializes the value it was given with the same generated writer, validates the JSON against
the same schema, and materializes a **fresh** `T`. A hand-built record that breaks a `[MinLength]`, a `[Range]`, a
`[RegularExpression]`, or a `null!` in a non-nullable member is caught, and the typed signature can't make the
validation unreachable. The cost is one small serialize per hardened-path call, and it is the price of INV-04. (A
`[SquishImpl]` that returns `JsonObject` goes through the same validation without the write step.)

### 5.10 `squished?` as a sibling entry point (P12)

For every `[Squish] public partial Task<T> XAsync(...)` the generator also emits
`public Task<Squished<T>> XDetailedAsync(...)` with the same parameters. `XAsync` is `(await XDetailedAsync(...)).Value`.

```csharp
public sealed record Squished<T>(
    T Value,
    bool IsSquished,
    string CallId,
    string? RequestId,
    Usage Usage,
    string? Model,
    string? Provider,
    IReadOnlyList<string> Models);
```

`IsSquished` is true when the LLM produced the value and false for `[SquishImpl]` and `[SquishFallback]`. `RequestId` names
the request that answered, and is null for a hardened-path return. The user's record stays clean. A `Detailed` name that
collides with a member is `SQZ0013`.

## 6. Routing and handoff

**Order of a call** (all on the caller's async context):

1. Resolve the definition (`Overlay` is precomputed per method at startup, per call only for `Handoff` options).
2. `[SquishWhen]`: true means go to the LLM. It receives the raw inputs, before any sanitizer (F-INPUT-03).
3. Otherwise run `[SquishImpl]` if present. No `[SquishImpl]` means the LLM.
4. Round-trip the return (5.9), or run the LLM path: build the payload, run the harness, validate.
5. On `InvalidOutputException` or `LlmException` from the LLM path, run `[SquishFallback]` if declared.

**Parameter binding.** `[SquishWhen]`, `[SquishImpl]`, `[SquishValidate]`, `[SquishFallback]`, `[SquishCheck]`, `IncludeWhen`,
`Compare`, and `[SquishSanitize]` methods name the inputs they want as parameters. Binding is by wire-independent
C# parameter name and exact type, any subset, any order. Reserved parameter types are filled by the engine:
`CancellationToken` (the call's token), `Handoff<T>` (in `[SquishImpl]` only), `T` (the typed result, in validators),
`SquishlingException` (in the fallback). The generator checks this and emits a typed call, so a mismatch is
`SQZ0010` at build time and there is no keyword introspection at runtime. This is the typed `Inputs` of P5, unpacked.
The generated `TriageInputs` (`readonly record struct`) is also public, for tests and the builder.

**No implementation (F-ROUTE-02).** There is no runtime "not implemented" signal. A unit with no `[SquishImpl]` has an LLM-only
generated body. A `[SquishWhen]` without a `[SquishImpl]` is `SQZ0017` (nothing to fall to).

**Handoff.**

```csharp
// Signatures only: bodies are generated or elided.
public sealed class Handoff<T>
{
    // Uses the call's CancellationToken.
    public Task<T> SquishAsync(HandoffOptions? options = null);
}

public sealed record HandoffOptions
{
    public string? Purpose { get; init; }
    public IReadOnlyList<string> AppendToPurpose { get; init; } = [];

    // string -> plain data (INV-16).
    public SquishContext Context { get; } = new();

    public string? Model { get; init; }

    // Replaces, never merges (F-LAYER-01).
    public IReadOnlyList<Step>? Steps { get; init; }

    public string? Provider { get; init; }

    // Merges key by key.
    public IReadOnlyDictionary<string, object?>? Params { get; init; }

    public CacheSetting? Cache { get; init; }
    public HarnessSetting? Harness { get; init; }
    public long? MaxTotalOutputTokens { get; init; }
    public long? MaxTotalInputTokens { get; init; }
}
```

The type has no schema, predicate, fallback, validator, or sanitizer members (F-LAYER-05). A `Handoff<T>` is created per
call, valid only while `[SquishImpl]` runs. After it returns, `SquishAsync` throws a `SquishlingException` ("handoff used outside the
implementation"). It is not a parameter of `[SquishFallback]`, `[SquishWhen]`, or any validator, so it can't be called from there (F-ROUTE-03).

**Declared rescue.** `[SquishRescue(typeof(ParseException), As = "parse_error")]` makes the generated wrapper catch
that type from `[SquishImpl]` and call the same handoff with `Context["parse_error"] = e`. Options of `squish!` are
named arguments (`[SquishRescue(typeof(E), AppendToPurpose = "...")]`). Rescue is active only while the implementation runs
(never for `[SquishWhen]`, the LLM path, or `[SquishFallback]`), is declared per class or method, and the first match wins, subclass first.
A `SquishlingException` and a `Testing` error are never rescued (INV-23).

## 7. Escalation, harness, params and cache

### 7.1 Steps

```csharp
public sealed record Step(string Model)
{
    public int Attempts { get; init; } = 1;
    public int? Priority { get; init; }
    public bool Rotate { get; init; } = true;
    public string? Provider { get; init; }
    public string? Adapter { get; init; }
    public IReadOnlyDictionary<string, object?>? Params { get; init; }
    public CacheSetting? Cache { get; init; }
    public bool ForwardRejected { get; init; } = true;
    public double? RetryTemperature { get; init; }

    // Builder form of IncludeWhen.
    public Func<SquishInputs, bool>? IncludeWhen { get; init; }

    // A bare model name is a one-attempt step.
    [SuppressMessage(
        "Usage",
        "CA2225:Operator overloads have named alternates",
        Justification = "A model-name literal is the intended spelling of a one-attempt step.")]
    public static implicit operator Step(string model) => new(model);
}
```

The attribute form is `[Step("model", Attempts = 2, Priority = 1, IncludeWhen = nameof(Enabled), ...)]`. Attributes
only carry constants, so `Params` on a step comes from the class's `[Param]` (or the builder), and `IncludeWhen` is a `nameof`.

### 7.2 Resolution

`Layers.Overlay(parent, child)` is one pure function over `SquishDefinition`. Levels, most specific first: `Handoff` options
or `[SquishRescue]` arguments, `[Squish]` and method-level attributes, class attributes (subclass first), `SquishlingOptions`, the
adapter's default model. Model/steps replace; harness and cache replace; params merge by key (null unsets); budgets merge limit by limit;
squawk and squawk_on resolve independently; sanitizers all run.

### 7.3 Harness options as records

```csharp
public enum HarnessKind
{
    Escalation,
    Squishsum,
    JudgedSquishsum,
}

public sealed record JudgedSquishsumOptions
{
    // Else the escalation's next stage.
    public Step? Judge { get; init; }

    public JudgeType Type { get; init; } = JudgeType.Chat;
    public double MinConfidence { get; init; } = 0.8;
    public string? JudgeInstructions { get; init; }
}
```

`[Harness(HarnessKind.JudgedSquishsum, Judge = "claude-opus-4-5", Compare = nameof(Same))]` is the attribute form. A
custom harness is `[Harness("my-harness")]` with options bound from named arguments.

### 7.4 Params, cache, budgets

- `[Param("temperature", 0)]` is repeatable. Reserved keys (`model`, `messages`, `tools`, `stream`, `response_format`, `cache_control`, and the structured-output keys) are `SQZ0005` and refused at runtime for builder input (INV-18).
- `CacheMode.System` is the default (`SquishlingOptions.DefaultCache`). `Request` and `Off` are explicit. `Scope` is Squishling's key and never reaches a provider.
- `MaxTotalOutputTokens`/`MaxTotalInputTokens` on `[Squishling]`, `[Squish]`, or `HandoffOptions`. `SquishDefaults.Unlimited` (-1) lifts an inherited limit.

### 7.5 The fluent builder

Same Definition, for dynamic cases (units built from configuration, library code, tests):

```csharp
var routine = new Regex("password reset|invoice copy", RegexOptions.IgnoreCase);
string tier = "enterprise";

SquishMethod<TriageInput, Triage> triage = SquishMethod.Define<TriageInput, Triage>("TicketTriager#Triage")
    .Purpose("Assign a priority and a team to a support ticket.")
    .Steps(new Step("claude-haiku-4-5") { Attempts = 2 }, "claude-sonnet-5-5")
    .Param("temperature", 0)
    .MaxTotalOutputTokens(25_000)
    .Context("customer_tier", () => tier)
    .When(input => !routine.IsMatch(input.TicketText))
    .Implementation(_ => new Triage(Priority.Low, "support", null))
    .Validate((result, _) => tier == "enterprise" && result.Priority == Priority.Low
        ? "enterprise tickets are never low"
        : Check.Ok)
    .Fallback((_, _) => new Triage(Priority.Medium, "support", null))
    .Build(runtime);

Triage triaged = await triage.InvokeAsync(new TriageInput(text), ct);
```

`TriageInput` is a record: its properties are the arguments (snake_case on the wire), and every callback gets it as a typed value (P5).
`TIn` and `TOut` need generated `SquishType`s (a `[SquishSchema]` attribute opts a type in and AOT-safe); without them the builder falls back to a
`[RequiresUnreferencedCode]` reflection path that derives the same schema from NRT metadata (`NullabilityInfoContext`). The builder adds no
semantics the attributes lack.

## 8. Errors and async/cancellation

### 8.1 Exception hierarchy

```text
SquishlingException : Exception
├── SquishConfigurationException        never retried, escalated, or given to a fallback
│   ├── RequestRejectedException        ProviderStatus, ProviderCode
│   ├── VerificationException           Report, Problems
│   └── MissingPackageException         (Adapter::MissingGemError: an adapter's package is absent)
├── InputRejectedException              Rejections: IReadOnlyList<InputRejection(Path, Message)>
├── InvalidOutputException              Errors, ErrorDetails, Raw, Attempts, Models, FinishReason, IsTruncated
│   ├── DisagreementException           Candidates, Verdict, Reason
│   └── BudgetExhaustedException        Limit, Max, Used
└── LlmException                        InnerException set only by adapters
    └── RateLimitException              RetryAfter: TimeSpan?
```

`SquishlingException` is a non-abstract public class so the runtime can raise it for misuse (a stale `Handoff`). The
configuration type is `SquishConfigurationException` because `System.Configuration.ConfigurationException` exists.
`LlmException` follows the .NET rule for acronyms of three or more letters. The user's own exceptions are never
caught-and-wrapped: user callbacks are awaited directly, and `ExceptionDispatchInfo` is used only to rethrow, which preserves the type (INV-08).
`Raw` is a `ModelOutput` (section 10.5) so a structured logger that reflects over exception properties can't print it.

Test-support exceptions (`UnscriptedRequestException`, `ProviderCallException`, `SquishTestSetupException`) derive from
`Exception`, not `SquishlingException` (INV-25).

### 8.2 Task, ValueTask, and cancellation

- The generated method returns what you declared, `Task<T>` (default) or `ValueTask<T>`. `[SquishImpl]` may be sync (`T`), `Task<T>`, or `ValueTask<T>`.
- A trailing `CancellationToken ct = default` is recognized by type and excluded from `arguments`. The analyzer
  hints (`SQZ1003`, info) when a squished method has none. The token is threaded to every `[SquishWhen]`/`[SquishImpl]`/validator/`Handoff` that declares one, to each
  `ISquishAdapter.CompleteAsync`, to concurrent sample requests, and to the budget wait (there is none: the engine never sleeps).
- A cancelled call throws `OperationCanceledException` unwrapped. It is never retried, never escalated, never given to `[SquishFallback]`,
  and never rescued by `[SquishRescue]`. A timeout the adapter raised itself is an `LlmException`; the adapter tells the two apart by `ct.IsCancellationRequested`.
- **Consistency on cancel.** Budget tallies and the conversation are per call, so they die with it. Rotation counters
  advance when a call *starts* (an `Interlocked.Increment`) and are never rolled back, so the order stays deterministic.
  A request in flight is never cut short *by Squishling's budget* (INV-07); caller cancellation is the caller's
  explicit choice and is passed to the adapter, which may abort the HTTP request.

### 8.3 Routing state

`AsyncLocal<RoutingFrame>` holds `{ Instance, MethodId, Phase (Predicate | Implementation | Fallback | Purpose | Llm), Level }`.
It flows across `await`. A call that arrives while the frame is for the same instance and method in the `Predicate`, `Fallback`, or `Purpose` phase is **nested**
and runs the implementation directly. A `base.X(...)` from an override reaches a base-class generated method whose `Level` differs from the frame's: that is `super`, one call. A
recursive call re-enters the most-derived entry (same `Level`): routed independently (F-ROUTE-05).

### 8.4 Callbacks and concurrency (INV-21)

The orchestrator is an `async` method that awaits without `ConfigureAwait(false)`, so every callback (`[SquishWhen]`,
`[SquishValidate]`, `[SquishFallback]`, `Compare`, `IncludeWhen`, squawk, outer-loop hooks) resumes on the caller's
`SynchronizationContext`/scheduler, one at a time, never inside a sample task. Only the adapter requests of `SamplesAsync`
are started concurrently (`Task.WhenAll`); each adapter uses `ConfigureAwait(false)` internally, and the continuation after
`WhenAll` is back on the caller's context. The `ExecutionContext` (and so `AsyncLocal` values and the Activity)
flows into the sample tasks. There is no Rails-executor analog and none is needed. Shared state (rotation counters,
registries) uses `Interlocked`, `ConcurrentDictionary`, or a lock. `Run` primitives throw `SquishConfigurationException` if called from another call's context
(checked by a captured call token, not a thread id, since async continuations change threads).

## 9. Inputs and files

**Plain data (F-INPUT-01, INV-16).** The generator writes each argument and each `[SquishContext]` value with a generated
writer. Accepted as plain data: JSON primitives, enums, `DateTimeOffset`/`DateOnly`/`TimeOnly`/`Guid`/`Uri`, arrays/lists/sets/`ImmutableArray`,
`Dictionary<string, T>` with plain `T` (as an input, a map is fine), records and `record struct`s of plain data, tuples,
`Exception` (class and message only), and the file types below. **Any other class is `SQZ0018` at build time and
`SquishConfigurationException` naming its type at runtime (for `object`-typed values)**, unless it implements `ISquishData`
(the `to_squishling` hook: `object ToSquishData()` returning plain data, and it wins over everything except `string` and the file types) or carries `[SquishData]`
(opting in to its public readable properties). So an EF entity or a DbContext can't be sent by accident. Nesting past 100 levels is an `InputRejectedException`.

**Pipeline (INV-14).** `PayloadPipeline.Build` runs on the caller's context in the routing wrapper (and in an apprentice's
`Prepare`, before a background hand-off). It normalizes the call's `{ arguments, context }` into a `JsonNode` tree, runs sanitizers, then serializes. Every
refusal is one `InputRejectedException` listing `InputRejection(Path, Message)` entries. String keys are masked as `[key]`; only
identifier-shaped member names (the author's own) are quoted; values, bytes, file names, and URLs never appear.

**Sanitizers (Extended).** `delegate JsonNode? Sanitize(JsonNode node, string path, Reject reject)`. Offered each data node,
parents first. The return replaces the node. Declared with `[SquishSanitize]`, `[Squish(Sanitize = ...)]`, or `SquishlingOptions.Sanitizer`. All levels run, and no
attribute or `Handoff` switches one off.

**Files (Extended).**

| Input | Recognized as |
|---|---|
| `SquishImage` (`FromPath`, `FromBytes`, `FromUrl(url, mediaType)`) | image part |
| `SquishDocument` (PDF) | document part |
| `FileInfo`, `Stream`, `ReadOnlyMemory<byte>`/`byte[]` with a known file signature | read as `SquishImage`, `SquishDocument`, or text |
| `Uri` with an image extension | image URL (never downloaded) |
| `ISquishFile` (an interface with `OpenRead()`, `MediaType`, `FileName`, `Length`) | any other file-like object; the optional `Squishling.AspNetCore` package adds `IFormFile.AsSquishFile()` |

C# has no safe duck-typing, so the core recognizes BCL types and the explicit `ISquishFile` contract; there is no reflection scan
for `OpenReadStream`. Files serialize as `{"attached_image": N}` / `{"attached_document": N}` placeholders (numbered per kind, deduplicated by SHA-256) plus content
parts for adapters that declare `SupportsImages`/`MediaTypes`. `SquishImage` and `SquishDocument` are `sealed` classes whose `ToString()`
and a `JsonConverter` describe them ("image/png, 1234 bytes") with no bytes and no URL query, and which are not `[Serializable]`
(INV-15). Limits: `MaxFiles`, `MaxFileBytes`, `MaxTotalFileBytes`; sizes are checked before reading where known (`FileInfo.Length`, `Stream.CanSeek`), and a streaming read stops one byte past the limit.

## 10. Observability

### 10.1 Logging

`ISquishLog` is the core's three-method sink (`IsEnabled(level)`, `Log(level, eventId, message, exception)`), with a no-op default. The
optional DI package registers an adapter to `ILogger<SquishRuntime>`, using `LoggerMessage`-style templated messages, so `ILogger` works with no core dependency.
Lines: debug when a call routes to the LLM; warnings on escalation and fallback. Never the response (INV-09, INV-27).

### 10.2 Squawk

```csharp
// r.Output is the raw text or null, r.Error is null if accepted, and r.Metadata is the SquawkMetadata.
[Squawk(nameof(Report), On = SquawkOn.Rejections | SquawkOn.Final)]
private ValueTask Report(SquawkReport r) => ValueTask.CompletedTask;
```

`SquawkMetadata` is a record holding `Label`, `Attempt`, `Attempts`, `Final`, `Repeated`, `Model`, `Provider`, `Params`, `Input`
(the sanitized payload), `Usage`, `FinishReason`, `Role`, `Sample`, `Stopped`, `CallId`, `Apprentice`, and the experiment tags.
It resolves per setting (method, class, options). It runs inline on the caller's context after each attempt, and its exceptions propagate. The final
report for a budget or disagreement stop is sent once (INV-13), by the invoker, for built-in and custom harnesses alike.

### 10.3 Outer-loop agents

```csharp
public interface IOuterLoopAgent
{
    // Wraps one provider request. `proceed` returns usage only: never input or output (INV-22).
    ValueTask AroundAsync(OuterLoopCall call, Func<ValueTask<Usage>> proceed, CancellationToken ct);
}

// The only output channel.
public interface IOuterLoopReport
{
    ValueTask ReportAsync(SquawkReport r);
}

public interface IInvalidOutputObserver
{
    ValueTask InvalidOutputAsync(Rejection r);
}

public interface IApprenticeObserver
{
    ValueTask ApprenticeAsync(ApprenticeReview r);
}

public interface IOutcomeObserver
{
    ValueTask OutcomeAsync(Outcome o);
}

public interface IExperimentObserver
{
    ValueTask ExposureAsync(Exposure e);

    ValueTask EndedAsync(ExperimentEnd e);
}

public interface IExperimentGate
{
    bool? IsRunning(string key, string fingerprint);
}
```

F-OBS-05's "called only when defined" is C#'s interface test: the runtime calls a hook only if the agent implements its interface (`agent is IOuterLoopReport r`).
`OuterLoopCall` holds label, purpose, harness, `HandedOff`, role/sample, attempt/attempts, model/provider, request type, `CallId`,
`RequestId`, `Adapter`, and experiment tags, with no input or output. A Coolhand agent is an optional package, **if and when a .NET Coolhand
client exists** (open question Q-6); the interface is the same.

### 10.4 Tracing and metrics (optional, in-box)

The core owns `ActivitySource("Squishling")` and `Meter("Squishling")` from `System.Diagnostics.DiagnosticSource`, which is part
of the .NET runtime. OpenTelemetry users add `.AddSource("Squishling").AddMeter("Squishling")` and need **no Squishling package**. Spans: `squishling.call`
and `squishling.request`; tags: label, model, provider, harness, attempt, role, outcome, token counts, `call_id`. Never input, output, or a prompt (the
purpose is as sensitive as the prompt itself, so it is opt-in as a tag: `SquishlingOptions.TracePurpose`). Meters: `squishling.calls` (tag `route=llm|hardened|fallback`),
`squishling.tokens`, `squishling.rejections`, `squishling.request.duration`. The optional `Squishling.Extensions.OpenTelemetry` package is one extension method that does both `AddSource`/`AddMeter`.

**Apprentice and experiments (Extended).**

```csharp
public sealed partial class TicketTriager
{
    [Apprentice(
        When = nameof(Sample),
        Compare = nameof(SameTeam),
        Key = nameof(TeamKey),
        Report = nameof(OnShadow),
        Goal = "Replace routing rules")]
    public partial Task<Triage> TriageAsync(string ticketText, CancellationToken ct = default);

    [SquishExperiment]
    private static ExperimentDefinition CheaperModel() => Experiment.On<TicketTriager>(nameof(TriageAsync))
        .Goal("Cut cost without losing accuracy")
        .Hypothesis(h => h.Lowers("cost").Holds("accuracy"))
        .Window(
            starts: new DateTimeOffset(2026, 1, 15, 0, 0, 0, TimeSpan.Zero),
            ends: new DateTimeOffset(2026, 2, 15, 0, 0, 0, TimeSpan.Zero))
        .SplitBy<TriageInputs>(inputs => inputs.TicketText)
        .Challenger(trafficPercent: 10, c => c.Steps("claude-haiku-4-5").RevertOn<TimeoutException>());
}
```

Apprentice mode always returns the hardened result: the shadow run is `Task`-scheduled after the caller's value is computed, runs through `Invoker`
(never `squish_fallback`), and any exception, the developer's `when`/`compare`/`key` included, goes to the report hook's `Error` and `ISquishLog`, never the caller (INV-10).
A background runner copies the inputs (records and collections deeply) and the result first. Experiment assignment is `SHA-256(key + "\0" + unit)`
mapped to 10,000 buckets (deterministic, stateless); the challenger builder has no members for fields, validators, the fallback, the predicate, or sanitizers (INV-11).

### 10.5 Secrets and model output

- **`Secret`**: `sealed class Secret`; `ToString()` is `"[REDACTED]"`; `[DebuggerDisplay("[REDACTED]")]`; a `JsonConverter<Secret>` writes `"[REDACTED]"`; not `[Serializable]`/`ISerializable`; no
  implicit conversion to `string`; one `Reveal()` method for the adapter's request code. Adapters keep keys and key-bearing headers in `Secret` fields, never plain fields or properties (INV-27).
- **`ModelOutput`**: the type of `InvalidOutputException.Raw`. `ToString()` is `"[model output: N chars]"`, with a `.Text` accessor and the same redacting converter.

## 11. Testing

### 11.1 The adapter contract

```csharp
public interface ISquishAdapter
{
    ValueTask<AdapterResponse> CompleteAsync(AdapterRequest request, CancellationToken ct);

    // Optional capabilities, as default interface members (net8+).
    bool IsAvailable => true;
    bool SupportsImages => false;
    bool SupportsJudgments => false;
    IReadOnlySet<string> MediaTypes(Step step) => FrozenSet<string>.Empty;
    ValueTask<JudgeResponse> JudgeAsync(JudgeRequest request, CancellationToken ct) =>
        throw new NotSupportedException();
}
```

`AdapterBase` (abstract, in core) supplies `HttpFailure(status, retryAfter, ...)` (429 -> `RateLimitException`; 408/413/5xx -> `LlmException`; 401/402/403/404/3xx
-> `SquishConfigurationException`; other 4xx -> `RequestRejectedException`), the `ContextLength(...)` hook (default: only a structured `context_length_exceeded` code), and `SanitizedCause(...)`
(INV-03). `AdapterRequest` holds label, model, provider, instructions, messages, the strict schema (as `JsonElement`), params, cache, adapter name. Adapters are stateless
and thread-safe, must raise only the taxonomy, and keep credentials in `Secret`s.

### 11.2 `FakeAdapter`

`Squishling.Testing` (optional, no test-framework dependency) ships `FakeAdapter : ISquishAdapter`, a real adapter installed through the same registry. No mocking
library is needed.

```csharp
public sealed class TicketTriagerTests
{
    [Fact]
    public async Task TriageAsync_ScriptedHaikuReply_SendsOneRequest()
    {
        var fake = new FakeAdapter();
        fake.Script(s =>
        {
            s.Step(model: "claude-haiku-4-5").Reply("""{"priority":"high","team":"api","note":null}""");

            // A typed value goes through the generated writer.
            s.Step(model: "claude-sonnet-5-5").Reply(new Triage(Priority.High, "api", null));
        });

        // AsyncLocal, so parallel tests don't collide.
        using IDisposable scope = SquishRuntime.Use(runtime.With(fake));
        var triager = new TicketTriager("free");

        await triager.TriageAsync("API down", TestContext.Current.CancellationToken);

        const string expected = """{"arguments":{"ticket_text":"API down"},"context":{"customer_tier":"free"}}""";
        Assert.Single(fake.Requests);
        Assert.Equal(expected, fake.Requests[0].UserJson);
    }
}
```

Rules select by step, model, provider, adapter, attempt, sample, judge, apprentice, or arm. Replies: JSON text, a typed value, `null`,
an exception, `Reply.With(model:, usage:)`, or `Fail.RateLimit(retryAfter: TimeSpan.FromSeconds(30))`/`ServerError()`/`Timeout()`/... (F-TEST-02). An unscripted request throws
`UnscriptedRequestException` (not a `SquishlingException`, INV-25).

### 11.3 Helpers

`SquishTesting.AssertNoLlmCall(() => ...)`, `AssertLlmCalls(n, ...)`, `ForbidProviderCalls()` (installs an adapter that throws `ProviderCallException`), `Result<T>(...)` (a real schema-validated `T` through
`Write`/`Read`, for stubbing callers), `Error.RateLimit(...)` (the real exception class), and `SquishUnit.Describe<TicketTriager>().Method("TriageAsync")` with `Preview(inputs)` (prompt and schema, no request),
`Validate(...)`, `FallbackFor(...)`, `ValidReplyFor`, `InvalidReplyFor`. Units are plain classes; for caller tests, declare an interface on the unit (`partial class TicketTriager : ITicketTriager`) and fake that.
Assertion failures throw `SquishTestException` (a plain `Exception`, which every test framework reports). `Squishling.Testing.Xunit` (optional) is a thin fixture and `ITestOutputHelper` `ISquishLog`.

## 12. Verification

**Runtime (F-VERIFY-01).** `runtime.Verify()` returns a `VerificationReport` (`Problems`, `Warnings`); `VerifyOrThrow()` raises `VerificationException`.
It walks `SquishRegistry`, which the generator fills from a `[ModuleInitializer]` per assembly. It checks, with **no request and no user callback invoked** (INV-20):
every definition's schema is strict and its patterns are in the ECMA subset, resolved steps/params/cache/harness are valid, harness names are registered, adapter
names resolve, `call_id:` inputs exist, and adapters are buildable and `IsAvailable` (it builds the default adapter but never calls `CompleteAsync`). Callable keyword checks are unnecessary: method signatures
are bound at build time. `AddSquishling().ValidateOnStart()` hooks `Verify()` into the host's startup validation. The registry holds `Type`s weakly
(`WeakReference<Type>`) so collectible `AssemblyLoadContext`s can unload.

**Build time (a bonus, not a replacement).** The generator and analyzer report, as compiler diagnostics (ids illustrative):

| Id | Severity | Meaning |
|---|---|---|
| `SQZ0001` | Error | `[Squish]` method is not `partial`, or its return is not `Task<T>`/`ValueTask<T>`. |
| `SQZ0002` | Error | Result type uses a refused construct (open map, oblivious nullability, `[Flags]`, `DateTime`, ...). |
| `SQZ0003` | Error | `[RegularExpression]` is outside the ECMA-262 subset (names the path, never a value). |
| `SQZ0004` | Error | `Model` and `[Step]` declared at one level. |
| `SQZ0005` | Error | Reserved `[Param]` key. |
| `SQZ0006` | Error | `Provider` without a model at the same level. |
| `SQZ0007` | Error | Ambiguous marker: several `[Squish]` methods and no `nameof` target. |
| `SQZ0008` | Error | `Priority` on some steps but not all. |
| `SQZ0009` | Error | `[SquishRescue]` names a refused type. |
| `SQZ0010` | Error | A hook's parameter doesn't match an input by name and type, or its return type is wrong. |
| `SQZ0011` | Error | `[Apprentice]` and `[SquishExperiment]` on one method. |
| `SQZ0012` | Error | Two members share a wire name. |
| `SQZ0013` | Error | A generated member collides with, or hides, an existing or inherited member (INV-19). |
| `SQZ0014` | Warning | A constructor default value on a schema property doesn't make it optional. |
| `SQZ0015` | Warning | A recursive type has no terminating path. |
| `SQZ0016` | Error | A polymorphic type has no discriminator name, or names it something other than `type` (F-SCHEMA-12). |
| `SQZ0017` | Warning | `[SquishWhen]` with no `[SquishImpl]`. |
| `SQZ0018` | Error | Argument or context type is not plain data and has no `ISquishData`/`[SquishData]`. |
| `SQZ1001` | Info | A unit has no `[SquishImpl]`: a hardening candidate. |
| `SQZ1002` | Info | Schema attribute on a record parameter without `[property: ...]`. |
| `SQZ1003` | Info | A squished method has no `CancellationToken`. |

Dynamic registration (the builder, configuration-driven steps) bypasses the compiler, which is why `Verify()` stays.

## 13. Packaging and ecosystem

### 13.1 Packages (ids TBD)

| Package | Contains |
|---|---|
| `Squishling` | The engine, the attributes, the `Definition`, the validator, the exception tree, the `Secret`, and the **OpenAI-compatible adapter** (`HttpClient`, in-box, no added dependency). **Bundles the generator and analyzer under `analyzers/dotnet/cs`** (build only). |
| `Squishling.Extensions.DependencyInjection` | `AddSquishling`, `AddSquished<T>()`, `ILogger` bridge, `IConfiguration` binding, `ValidateOnStart`. Optional; not an adapter. |
| `Squishling.Extensions.OpenTelemetry` | One method over `AddSource`/`AddMeter`. |
| `Squishling.Testing` / `Squishling.Testing.Xunit` | `FakeAdapter` and helpers; xUnit fixture. |
| `Squishling.AspNetCore` | `IFormFile.AsSquishFile()`. |

Versions track the shared spec version, with per-implementation patch levels. Packages are signed, with SourceLink and a deterministic build.

### 13.2 Dependency budget

**Required (NuGet) dependencies of `Squishling`: none.** The core uses only parts of the .NET runtime itself:

| Required (in-box) | Why | Alternative considered | Invariant protected |
|---|---|---|---|
| `System.Text.Json` (`Utf8JsonReader`/`Writer`, `JsonDocument`, `JsonNode`; **not** reflection `JsonSerializer`) | The wire JSON, the reply parser, schema emission | Newtonsoft.Json (an extra dependency, slower, not AOT-clean) | INV-05 (parse errors at positions, no response in messages), INV-26 |
| `System.Text.RegularExpressions` (`NonBacktracking`) behind `EcmaPattern` | `pattern` with ECMA-262 semantics | A regex package (none implements ECMA-262 on .NET); `RegexOptions.ECMAScript` alone (wrong `$`, restricted) | INV-05 |
| `System.Diagnostics.DiagnosticSource` | `ActivitySource`, `Meter`, so OpenTelemetry needs no package | `OpenTelemetry.Api` (a dependency for no gain) | INV-26 |
| `System.Threading` (`AsyncLocal`, `Interlocked`, `Channel` from `System.Threading.Channels`) | Routing state, rotation counters, the background apprentice runner | none | INV-21 |
| **In-house** `SchemaValidator` and `EcmaPattern` (13.3) | Local validation of the strict dialect | `JsonSchema.Net` (see 13.3) | INV-01, INV-05 |

**Build-time only (never in the app's assembly graph).** `Squishling.Generators` (netstandard2.0; depends on
`Microsoft.CodeAnalysis.CSharp` at build time, with `PrivateAssets="all"`; it ships in `analyzers/dotnet/cs`, not `lib/`). A deployed app's `.deps.json` has no Roslyn.

**Optional packages (each buys one thing).**

| Package | Depends on | What it buys | Why not core | Invariant |
|---|---|---|---|---|
| `Squishling.Extensions.DependencyInjection` | `Microsoft.Extensions.DependencyInjection.Abstractions`, `.Options`, `.Logging.Abstractions`, `.Hosting.Abstractions` | `AddSquishling`, `ILogger`, options binding, `ValidateOnStart`, keyed adapters | DI is a host concern | INV-26 |
| `Squishling.Extensions.OpenTelemetry` | `OpenTelemetry` | One-line setup | The core already emits in-box telemetry | INV-26 |
| `Squishling.Testing` | none | `FakeAdapter` (a scripted test adapter, not a provider adapter), assertions, previews | Test code stays out of production | INV-25 |
| `Squishling.Testing.Xunit` | `xunit.v3.extensibility.core` | Fixture and log sink | Framework coupling | INV-25 |
| `Squishling.AspNetCore` | `Microsoft.AspNetCore.App` (framework reference) | `IFormFile` to `ISquishFile` | Web coupling | INV-26 |
| Provider SDK wrappers (**not planned**) | the SDK | Provider-specific features | Never in core, and not in the initial scope | INV-02 |
| `Squishling.Schema.JsonEverything` (**not planned**, Q-3) | `JsonSchema.Net` | Arbitrary raw JSON Schema | Optional extension, only if needed | INV-05 |

### 13.3 The JSON Schema validator decision

**Decision: an in-house validator for a closed keyword set, with no JSON Schema package in core.** This overrides the
guide's default ("a hand-rolled validator is a larger risk than the dependency") for these reasons, and states the mitigation:

1. **The schema is ours.** The generator emits every schema from a record. The dialect is closed: `type`, `properties`, `required`, `additionalProperties: false`,
   `items`, `prefixItems`, `enum`, `anyOf`, `$ref`/`$defs` (local only), `minLength`/`maxLength`, `pattern`, `minimum`/`maximum`, `minItems`/`maxItems`,
   `format` (the five listed in 5.1), and the local-only `if`/`then`/`else`, `dependentRequired`, `dependentSchemas`. That is roughly 600 lines, not a general validator.
2. **A library wouldn't give INV-05 anyway.** `pattern` needs our `EcmaPattern` translation whichever validator runs; the library's regex handling would be bypassed or
   patched. And local-only keywords, integer coercion (F-SCHEMA-06), and the path/message format (INV-09: paths, never values) are ours to control.
3. **Supply chain and churn.** A schema library pulls a small tree of transitive packages (and has changed major versions and its dialect handling repeatedly). That is more surface on the one path that touches model output.
4. **Honest scope.** A raw schema (F-SCHEMA-10) is accepted only if every keyword is in the set above; otherwise `SquishConfigurationException` lists the
   unsupported keyword *paths*. Refusing is consistent with INV-05: a keyword we can't enforce locally can't be relied on.

**Mitigation.** The validator is covered by (a) the shared conformance suite, (b) the applicable subset of the official JSON-Schema-Test-Suite, which runs in CI as a dev-only fixture, and
(c) a fuzz test comparing it with the generated reader. If a gap appears, the answer is an optional `ISchemaValidator` package, not a core dependency (Q-3).

### 13.4 Target frameworks, AOT, trimming

- **Libraries target `net8.0`, with `net10.0` as the primary.** `net8.0` is the floor because the implementation relies on `required`/records, C# 12 collection expressions, default interface members, keyed DI, `NonBacktracking`, and `FrozenSet`; .NET 8 is out of its support window, so the floor is reassessed at the next major. The generator targets `netstandard2.0` (Roslyn's requirement) and C# 12+ for consumers.
- **AOT and trimming.** `IsAotCompatible` and `IsTrimmable` are true for the core, which includes the OpenAI-compatible adapter. The generated path is reflection-free. The reflection fallback lives in `Squishling.Reflection`, is annotated
  `[RequiresUnreferencedCode]`/`[RequiresDynamicCode]`, and nothing in the core links it unless the builder's reflection overload is used. The OpenAI-compatible adapter (and any later adapter) serializes requests with its own source-generated `JsonSerializerContext`.
- **No `Reflection.Emit`, no `Expression.Compile`, no `dynamic`.**

### 13.5 Tooling and style

Everything here is **development-only**: none of it is a runtime dependency, none is added to the dependency budget in 13.2,
and none reaches the packed `Squishling` package (P10, INV-26). The bar is the C# counterpart of Ruby's `bundle exec rake`
plus the exhale gate, run as one command. The spec's own snippets follow the same rules (a `csharp` fence is written as
`dotnet format` leaves it, with 4 spaces, no tabs, and at most 120 columns).

| Concern | Tools and settings | Why |
|---|---|---|
| Formatter | `dotnet format` (SDK-bundled), driven by the repo `.editorconfig`: 4-space indent, LF, UTF-8, file-scoped namespaces, `using` directives outside the namespace with `System` first, braces on their own line, 120 columns. Check mode: `dotnet format --verify-no-changes`. `IDE0055` is also an error, so `dotnet build` fails on a formatting diff | The in-box tool with Microsoft's default profile, so a contributor finds nothing surprising. It does not wrap lines, so the 120-column limit is a `git grep` check in the one command. It is the only formatter: no CSharpier, and no StyleCop layout rules that could disagree |
| Linter and static analysis | .NET SDK analyzers at `AnalysisLevel` `latest-all` with `EnforceCodeStyleInBuild`; `Microsoft.CodeAnalysis.PublicApiAnalyzers` (`RS0016`/`RS0017`, surface in `PublicAPI.Shipped.txt`); `Microsoft.CodeAnalysis.BannedApiAnalyzers` (`BannedSymbols.txt`: `JsonSerializer`, `LambdaExpression.Compile`, `Thread.Sleep`, `Task.Delay`); `xunit.analyzers` in tests; `Microsoft.CodeAnalysis.Analyzers` and `AnalyzerReleases.Shipped.md` for the generator's `SQZ` ids. `TreatWarningsAsErrors`. Suppressions are recorded only by `[SuppressMessage(..., Justification = "...")]` at the narrowest scope, or by a folder `.editorconfig` line with a comment naming the INV or section. `#pragma warning disable` and `<NoWarn>` are banned | One strictness level, no per-rule opt-in. The public-API files turn "don't break the surface without a migration path" into a build failure, and the banned list holds the design rules the compiler can't see (no reflection serialization, no sleeping engine) |
| Type and nullability checking | `<Nullable>enable</Nullable>` with every `CS86xx` nullability warning an error, `<LangVersion>12.0</LangVersion>` (the floor, 13.4), `IsAotCompatible` (the trim and AOT analyzers `IL2xxx`/`IL3xxx` are errors), `<ImplicitUsings>enable</ImplicitUsings>`. The `!` operator and `#nullable disable` are banned in `src/` | The strictest level the compiler supports from day one. The generator refuses oblivious types (5.1), so the library holds itself to the same rule |
| Test framework | xUnit.net v3 (`xunit.v3`, `xunit.runner.visualstudio`), plain `Assert.*` (no assertion or mocking library). The scripted adapter is installed per test with `using IDisposable scope = SquishRuntime.Use(runtime.With(fake))` (an `AsyncLocal`, so tests run in parallel), and a `[ModuleInitializer]` in each test assembly calls `ForbidProviderCalls()` so an unscripted request fails the run (F-TEST-01, F-TEST-04). Generator tests drive `CSharpGeneratorDriver` and assert on diagnostic ids and emitted text, then compile the emitted code. Live provider tests live in `examples/` and never run in CI | xUnit is the default for .NET libraries. The fake is a real `ISquishAdapter` (INV-25), so no mocking library is needed |
| Property or fuzz tests | FsCheck 3 (`FsCheck.Xunit.v3`), 1,000 cases per property in CI, seed printed on failure. Targets: the reply parser (arbitrary text never throws anything but `InvalidOutputException` and never echoes the reply, INV-09), `SchemaValidator` against the generated reader (13.3 c), `EcmaPattern` (matches the reference ECMA-262 results, including `$` before a final `\n`, INV-05), and the snake_case wire-name policy (5.7) | These are the parts that parse model output or translate syntax, where a hand-written example misses the corner |
| Conformance runner | `conformance/` is a git submodule pinned to a shared-repo commit. One `[Theory]` per area reads `conformance/**/*.json` with `System.Text.Json`, builds each `definition` through the fluent builder (7.5), plays the `script` on `FakeAdapter`, and compares the result or error. The display name is the fixture id, and a case fails if any ID in its `covers` list is absent from this spec. The JSON-Schema-Test-Suite subset (13.3) runs the same way | The suite is language-neutral, so it runs in the implementation's own framework and its own failures read like any other test |
| Coverage | Coverlet (`coverlet.msbuild`): at least 90% line and 80% branch on `Squishling`, measured per target framework, as a failing threshold. `[GeneratedCode]` is excluded, and `[ExcludeFromCodeCoverage]` needs a `Justification`. The floor is never lowered to get green | A threshold in the build is a gate, and a report is not |
| Duplication and complexity | Duplication: `jscpd` 4 over `src/` and `tests/` (`--min-lines 8 --min-tokens 70 --threshold 1`, generated code ignored). Complexity: `CA1502` cyclomatic complexity 10 per method, `CA1506` class coupling 95 per member and 40 per type, set in `CodeMetricsConfig.txt` | The counterpart of exhale: new duplicate code or a method over the floor fails CI, and tests are included in the sweep |
| Supply chain | Central Package Management (`Directory.Packages.props`, transitive pinning) with committed `packages.lock.json`, restored with `--locked-mode`. `NuGetAudit` with `NuGetAuditMode` `all` and `NU1901`-`NU1904` as errors, plus `dotnet list package --vulnerable --include-transitive` in the log. Licenses by `nuget-license` against an allow-list. Tools pinned in `.config/dotnet-tools.json`, Actions pinned by SHA. `dotnet pack` runs from a clean checkout and the `.nuspec` of `Squishling` must list no `<dependency>`. A smoke test installs the packed package in a new project and runs a unit, once as a trimmed Native AOT publish | A frozen graph that audits clean, with the zero-dependency rule (INV-26) checked on the artifact itself |
| CI matrix | `ubuntu-latest`, `windows-latest`, `macos-latest`, each on `net8.0` (the floor) and `net10.0` (primary, latest): the tests are multi-targeted and run with `dotnet test -f`. `global.json` pins the SDK with `rollForward: latestFeature`. The Native AOT smoke test runs on Linux and Windows | The floor catches a newer API used by accident. The AOT leg proves the reflection-free claim (13.4) |
| Docs | `eng/DocSnippets` compiles every `csharp` fence in the README and `docs/` against the built package, wrapping fragments in a class. An elided illustration is allow-listed by path with a reason | Docs that compile can't rot |
| One command | `pwsh ./check.ps1` | PowerShell 7 is on every CI image and developer platform. It runs everything above, in order, and CI calls the same script |

**Configuration sketch.** The key lines, written as the tools leave them. XML, JSON, and INI files are not touched by
`dotnet format`, so the 2-space indent for them is an editor setting.

`.editorconfig`

```ini
root = true

[*]
charset = utf-8
end_of_line = lf
insert_final_newline = true
trim_trailing_whitespace = true
indent_style = space
indent_size = 4

[*.{csproj,props,targets,json,yml}]
indent_size = 2

[*.cs]
max_line_length = 120
csharp_style_namespace_declarations = file_scoped:error
csharp_using_directive_placement = outside_namespace:error
dotnet_sort_system_directives_first = true
dotnet_separate_import_directive_groups = false
csharp_new_line_before_open_brace = all
dotnet_style_require_accessibility_modifiers = always:error
csharp_style_var_for_built_in_types = false:warning
csharp_style_var_when_type_is_apparent = true:warning
csharp_style_var_elsewhere = false:warning
dotnet_diagnostic.IDE0055.severity = error
dotnet_diagnostic.IDE0005.severity = error

dotnet_naming_rule.async_methods_end_in_async.severity = error
dotnet_naming_rule.async_methods_end_in_async.symbols = async_methods
dotnet_naming_rule.async_methods_end_in_async.style = ends_in_async
dotnet_naming_symbols.async_methods.applicable_kinds = method
dotnet_naming_symbols.async_methods.required_modifiers = async
dotnet_naming_style.ends_in_async.capitalization = pascal_case
dotnet_naming_style.ends_in_async.required_suffix = Async
```

`src/Squishling/Engine/.editorconfig` and `tests/.editorconfig` (a suppression is a line plus its reason)

```ini
[*.cs]
# INV-21: callbacks resume on the caller's context, so the orchestrator never uses ConfigureAwait(false) (8.4).
dotnet_diagnostic.CA2007.severity = none
```

```ini
[*.cs]
# Test names are Method_Scenario_Expectation, and xunit.analyzers forbids ConfigureAwait(false) in tests.
dotnet_diagnostic.CA1707.severity = none
dotnet_diagnostic.CA2007.severity = none
```

`Directory.Build.props`

```xml
<Project>
  <PropertyGroup>
    <TargetFrameworks>net8.0;net10.0</TargetFrameworks>
    <LangVersion>12.0</LangVersion>
    <Nullable>enable</Nullable>
    <ImplicitUsings>enable</ImplicitUsings>
    <TreatWarningsAsErrors>true</TreatWarningsAsErrors>
    <AnalysisLevel>latest-all</AnalysisLevel>
    <EnforceCodeStyleInBuild>true</EnforceCodeStyleInBuild>
    <GenerateDocumentationFile>true</GenerateDocumentationFile>
    <Deterministic>true</Deterministic>
    <RestorePackagesWithLockFile>true</RestorePackagesWithLockFile>
    <NuGetAudit>true</NuGetAudit>
    <NuGetAuditMode>all</NuGetAuditMode>
    <NuGetAuditLevel>low</NuGetAuditLevel>
    <WarningsAsErrors>$(WarningsAsErrors);NU1901;NU1902;NU1903;NU1904</WarningsAsErrors>
  </PropertyGroup>
</Project>
```

`check.ps1` (the one command; CI runs the same file)

```powershell
#!/usr/bin/env pwsh
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true

dotnet tool restore
dotnet restore --locked-mode
dotnet format --verify-no-changes --no-restore
dotnet build --no-restore --no-incremental -warnaserror
dotnet test --no-build /p:CollectCoverage=true /p:Threshold='90,80' /p:ThresholdType='line,branch'
dotnet list package --vulnerable --include-transitive
npx --yes jscpd@4 src tests --min-lines 8 --min-tokens 70 --threshold 1
# 120 columns, no #pragma warning disable, no <NoWarn>, every SuppressMessage has a Justification.
./eng/text-checks.ps1
# Pack from a clean checkout, no <dependency>, install and run, then the AOT publish.
./eng/pack-smoke.ps1
```

**Style conventions.** The compiler and the analyzers enforce what they can, and review holds the rest.

- **Units and entry points.** A unit is a `sealed partial` class named for the thing it does (`TicketTriager`). Entry points are `VerbAsync`, and the generated `VerbDetailedAsync` sibling (P12) is never hand-written. Hook methods are named for what they decide (`NeedsModel`, `EnterpriseNeverLow`), are `private`, and are `static` unless they read instance state (`CA1822` enforces it). A hook's input parameters repeat the entry point's names exactly, since they bind by name (6), and an input it doesn't need is left out, not discarded.
- **Wire names.** C# stays `PascalCase`, with `camelCase` parameters, and the wire is `snake_case` by the one policy in 5.7. `[JsonPropertyName]` appears only on a DTO shared with the app, and `[Wire]` only with a comment giving the reason. Enum members and discriminator values follow the same policy, so none is spelled twice.
- **Types.** Results are positional `record`s, one parameter per line once there are more than two or any carries an attribute (`[property: Description(...)]`). Multi-line enums, initializers, and collection expressions end in a trailing comma. `?` marks a schema-nullable value only, never "unset" (5.2). Every public member has an XML doc (`CS1591` is an error), and a doc comment is never a purpose (F-DECL-02).
- **Async.** A `CancellationToken` is the last parameter and is named `ct` (the one abbreviation allowed, as in `ISquishAdapter`). Adapters call `ConfigureAwait(false)` (`CA2007` stays on), and only the orchestrator is exempt, by the folder `.editorconfig` above. Nothing in `src/` sleeps (`BannedSymbols.txt`).
- **Tests.** Names are `Method_Scenario_Expectation` (`TriageAsync_ScriptedHaikuReply_SendsOneRequest`), one behavior per test. A conformance case is named by its fixture id (`escalation.rate-limit-skips-step`). Tests use the scripted adapter, never a mock, and no test sleeps, skips, or loses an assertion to get green.
- **Suppressions.** Narrowest scope, a `Justification` that names the INV, section, or reason, and never `#pragma` or `<NoWarn>`.
- **Comments and layout.** A comment is a sentence on its own line above the code. There are no aligned trailing comments, no hand-aligned columns, and one space before a trailing `//`. A diagnostic id (`SQZ####`) gets a test that asserts it.

### 13.6 Supported adapters

The initial scope has exactly one provider adapter: the native OpenAI-compatible one, built and maintained with the
implementation, in the core assembly, on `HttpClient` (F-ADAPT-07). OpenTelemetry, DI, ASP.NET, and test packages are not adapters.

| Adapter | Where | Status |
|---|---|---|
| OpenAI-compatible (`OpenAICompatibleAdapter`, F-ADAPT-07) | Core assembly `Squishling` | Core, initial scope. Reaches OpenAI, Ollama, vLLM, LM Studio, Together, Groq, and any Chat Completions server. |
| `FakeAdapter` (F-TEST-01) | `Squishling.Testing` | Scripted test adapter, not a provider adapter. |
| Your own (`ISquishAdapter`, registered through `AdapterRegistry`, F-ADAPT-03) | Yours | Supported from the first release. |
| `Microsoft.Extensions.AI` (`IChatClient`, F-ADAPT-08) | Would be a separate optional package | Later, Extended, on demand. Not in the initial scope. |

**Later (not in the initial scope).** A `Microsoft.Extensions.AI` `IChatClient` adapter (a candidate package id,
`Squishling.Adapters.ExtensionsAI`) could reach Azure OpenAI, Anthropic Claude, Google Gemini, and `IChatClient` middleware. It is a candidate
only: nothing is promised or planned for the first release, and the core does not change if it is added (see Q-7).

## 14. Invariant conformance

| ID | How this design satisfies it |
|---|---|
| INV-01 | The generator emits only strict schemas: every property required, `additionalProperties: false`, at the root, nested objects, `items`, `$defs`, union branches, and every `$ref` target. There is no `strict` switch. Refusals are listed in 5.1, and a raw schema is checked by `SchemaStrictness` and refused with JSON paths. |
| INV-02 | Only `ISquishAdapter` implementations call a provider. The engine has no HTTP client and no SDK; the OpenAI-compatible adapter (in core, on `HttpClient`) is the only built-in one. Built-in and custom adapters share `AdapterRegistry`. The `ISquishAdapter` contract is stateless and thread-safe. |
| INV-03 | `AdapterBase.HttpFailure`/`ContextLength` classify. The engine switches on exception types (`LlmException`, `RateLimitException`, `SquishConfigurationException`, `RequestRejectedException`) only, never on a status or message. |
| INV-04 | Every return (LLM, `[SquishImpl]`, `[SquishFallback]`) is validated against the schema and materialized as a fresh `T` (5.9). |
| INV-05 | The in-house validator checks every reply locally. Conditional keywords are local-only and stripped before the schema reaches an adapter. `EcmaPattern` gives ECMA-262 `^`/`$` semantics, and unsupported syntax fails the build or the schema build with the path (5.8, 13.3). |
| INV-06 | Attempts come from `Step.Attempts` only. `Model` is one attempt. There is no retry count, and levels replace, never merge. |
| INV-07 | The budget is checked before each request against `Interlocked` tallies. A request in flight is never cut short by it. `BudgetExhaustedException` is an `InvalidOutputException`. |
| INV-08 | One `SquishlingException` base. User callbacks are awaited directly and never wrapped. The apprentice shadow run is the documented exception. |
| INV-09 | Output leaves only through `InvalidOutputException.Raw` (a redacting `ModelOutput`), `[Squawk]`, an agent's `IOuterLoopReport`, and an apprentice's `report`. Messages and logs carry positions and paths. Telemetry carries no input or output. |
| INV-10 | The apprentice shadow run is a separate scheduled `Task` after the caller's value exists. Every failure goes to the report hook's `Error` and `ISquishLog`. |
| INV-11 | The challenger builder has no members for fields, validators, fallback, predicate, or sanitizers. Assignment is a stateless SHA-256 bucket. A failing challenger reverts to the champion. |
| INV-12 | The `Run` gives each call a UUID `CallId` and each request `"<call_id>.<n>"` (a mutex-free `Interlocked` counter). It goes to agents, squawk, and reports, never the provider. |
| INV-13 | The invoker sends one final report for a `BudgetExhaustedException` or `DisagreementException`, tracked by a per-call flag, before the fallback runs. |
| INV-14 | `PayloadPipeline` normalizes, sanitizes, and serializes in that order on the caller's context. Every refusal is one `InputRejectedException` listing paths. |
| INV-15 | `SquishImage`/`SquishDocument` have a concealing `ToString`, a describing converter, and no `[Serializable]`. The bytes reach only the adapter's content part. |
| INV-16 | Only named parameters, `[SquishContext]` members, `Handoff` context, and `SourceOf` leave. A class that isn't plain data is `SQZ0018` or a `SquishConfigurationException` unless it implements `ISquishData`/`[SquishData]`. |
| INV-17 | `CacheMode.System` is the default, and the cache point is at the end of the system prompt. `Request` is opt-in. `Scope` never reaches a provider. |
| INV-18 | Reserved `[Param]`/`Params` keys are `SQZ0005` and refused at runtime. A `cache_control` param is refused by the adapters that own `cache`. |
| INV-19 | A partial class can't silently shadow a member: duplicates are compiler errors, and `SQZ0013` covers hiding inherited members and the generated `…DetailedAsync`/`…Inputs` names. |
| INV-20 | `Verify()` inspects definitions only. It never calls `CompleteAsync` or a user callback. The generator checks hook signatures at build time. |
| INV-21 | Routing state is `AsyncLocal`. Shared state uses `Interlocked`/`ConcurrentDictionary`/lock. Only adapter requests of samples run concurrently, and callbacks run on the caller's context (8.4). |
| INV-22 | `IOuterLoopAgent.AroundAsync` gets an `OuterLoopCall` and returns `Usage` through a `Func<ValueTask<Usage>>`, so output can't reach it. Output reaches an agent only through `IOuterLoopReport`. |
| INV-23 | Harnesses return `Produced<T>` (an `internal` constructor), so validation can't be skipped. `[SquishFallback]` is the only fallback. `[SquishRescue]` only wraps the implementation and only hands off. |
| INV-24 | `SquishConfigurationException` and `InputRejectedException` are never retried, escalated, or given to a fallback, by exception type in the engine's single `catch` filter. |
| INV-25 | `Squishling.Testing` is optional and framework-free. `FakeAdapter` is a real `ISquishAdapter`. Its errors derive from `Exception`, not `SquishlingException`. |
| INV-26 | The core has zero NuGet runtime dependencies. No provider SDK, no HTTP library. Generators and test packages stay out of the runtime graph (13.2). |
| INV-27 | Credentials live in `Secret`. Exceptions carry class names and statuses, never a provider's body or message. `ProviderFailure` is a sanitized stand-in for `InnerException`. |

## 15. Deviations from Ruby, and open questions

### Deviations

| # | Deviation | Reason |
|---|---|---|
| D-1 | Async only; no synchronous entry point | I/O-bound call in a language where sync-over-async is a known hazard. A caller who must can block on the `Task`. |
| D-2 | `NotImplementedException` in `[SquishImpl]` is **not** a route trigger | Bodyless partials make it unnecessary, and a runtime "I'm not implemented" signal would make a real bug route silently to the LLM (the guide forbids a runtime exception for this). |
| D-3 | A raw JSON Schema is accepted only within the supported keyword set | We must enforce locally what we send (INV-05). Q-3. |
| D-4 | A multi-branch union is a typed abstract-record hierarchy, not a plain hash | The type system gives a typed, exhaustive result. The wire (anyOf with a discriminator) is as specified. |
| D-5 | A tuple has a fixed, closed prefix (`ValueTuple`); no open `of:` rest | A typed rest has no C# form. Use an array of records. |
| D-6 | No `Klass.call` shorthand, no default `call` entry point | No such convention in C#. |
| D-7 | `squish_validate`/fallback/etc. are marker methods, not blocks | Attributes can't hold callables, and `nameof`/markers keep the unit navigable. |
| D-8 | Ambient `SquishRuntime.Default` exists beside DI | A zero-argument `new TicketTriager(...)` has to work in scripts and tests. Q-1. |
| D-9 | The exception is `SquishConfigurationException`, not `ConfigurationException` | Avoids the clash with `System.Configuration`. |
| D-10 | A shadow run swallows the developer's own `when`/`compare`/`key` exceptions into the report hook | Same as the reference's deliberate exception to INV-08 (INV-10). Not new; recorded for completeness. |

### Open questions

| # | Question | Recommendation |
|---|---|---|
| Q-1 | How should a unit get the runtime: ambient default plus `AddSquished<T>()` attach, or required constructor injection (generator emits a constructor)? | Keep the ambient plus attach design. A generated constructor fights primary constructors and user constructors. Revisit if analyzers show confusion. |
| Q-2 | Should `Microsoft.Extensions.Logging.Abstractions` be a required dependency so `ILogger` is native in core? | No. Keep `ISquishLog` in core with the DI-package bridge: zero required packages is the stronger story. Reverse only if reviewers weigh `ILogger` above leanness. |
| Q-3 | Ship an optional `ISchemaValidator` package over a JSON Schema library for arbitrary raw schemas? | Not now. Ship the closed dialect and the conformance suite, and add the package only on demand. |
| Q-4 | Does wrapping a non-object root as `{"value": ...}` need a reference-spec entry? | Resolved: F-SCHEMA-13 specifies it once so every implementation wraps the same way. |
| Q-5 | Honor `[JsonPropertyName]` as a wire name (5.7)? | Yes, for shared DTOs, with `[Wire]` winning. If this proves surprising, make it opt-in per type. |
| Q-6 | Is there a .NET Coolhand client for a Coolhand outer-loop agent package? | Unknown. Define the interfaces now and ship the package only when a client exists. |
| Q-7 | Relevant only if the later `Microsoft.Extensions.AI` adapter (13.6) is built: does `Microsoft.Extensions.AI` expose a strict-mode flag on `ChatResponseFormat.ForJsonSchema`? INV-01 needs strict requested. | Not a blocker for the initial scope. If the adapter is built, verify against the current package. If not, the adapter sets the provider's `strict` through `AdditionalProperties`/raw representation and `Verify()` warns if the wrapped client can't honor it. |
| Q-8 | Per-unit overrides from `IConfiguration` (change a unit's steps without redeploy) would add a layer the reference doesn't have. | Out of Core. Propose it as a reference-spec change (a new layer between method and class) before building it. |
