# Squishling for Java: implementation spec

The Java implementation of Squishling. It follows the [translation guide](translation-guide.md) and is judged against the
[Ruby reference](ruby-reference.md): every feature (`F-*`) has a row in section 4, and every invariant (`INV-*`) has a
line in section 14. Group and artifact coordinates (`dev.squishling:*`) and package names are **illustrative**
until the project registers them. Every Java snippet is illustrative, and the names are consistent across the
document (`TicketTriager`, `Triage`, `Priority`, `InvoiceExtractor`). Snippets are laid out as google-java-format's AOSP
profile would leave them (4-space indent, 100 columns, section 13 "Tooling and style"), and they omit imports and
bodies except where shown.

## 1. Design goals and idioms

The implementation is judged in this order: faithful to the invariants, then native Java, then lean, then everything else.

| Goal | What it means in this implementation |
|---|---|
| Native | Annotations on an abstract type, **records** and **enums** as the schema, **sealed interfaces** as unions, unchecked exceptions, builders for dynamic cases, `Optional`/`@Nullable` for "not provided", `System.Logger`, `ServiceLoader`, `java.net.http`. |
| One atomic unit | One `@Squishling` type holds the purpose, the contract, the routing predicate, the code, the validators, and the fallback (section 2). |
| Readable | A reader sees the escalation, the schema type, `@SquishWhen`, and the fallback in one file. Generated code is never something you read to understand a unit. |
| Ecosystem-friendly | Plain Maven/Gradle annotation processing, Spring bean registration, JUnit 5, SLF4J through `System.Logger` bridges, and OpenTelemetry as an optional observability package. Provider access is one native OpenAI-compatible adapter in core. |
| Faithful | The engine is language-neutral behind one `Definition` (translation guide section 4). The conformance suite loads it and runs the shared fixtures. |
| Lean | One required third-party library (a JSON Schema validator). Everything else is the JDK (section 13). |

**Idioms this implementation commits to**

- **Type is schema (P4).** A record is the strict JSON Schema. Annotations on components add descriptions and constraints.
- **Generated code, not proxies.** An annotation processor writes a subclass (or implementation) of the unit. This is the Retrofit / Spring Data / Dagger shape, and it is what lets abstract classes work, makes parameter names available without `-parameters`, and turns mistakes into compile errors.
- **Blocking calls on virtual threads.** The API is synchronous. Concurrency is the caller's executor, and samples use virtual threads (section 8). No `CompletableFuture`-colored API is needed.
- **Callbacks are ordinary methods of the unit** with the contract's own parameters. There is no `Inputs` value to unpack and no keyword introspection (P5).
- **Nothing ambient.** `squish!` becomes a `Handoff<R>` parameter. Routing state is internal, and callers never read it.
- **Minimum Java 21.** Records, sealed types, pattern-matching `switch`, and virtual threads are final in 21. No preview API is used (section 8, ScopedValue).

## 2. The atomic unit

**Decision.** The unit is an **`@Squishling`-annotated abstract class or interface**. An annotation processor generates
the concrete class (`TicketTriager_Squished`). The unit is split into a *contract* and optional *code*:

| Member | Annotation | Meaning |
|---|---|---|
| An abstract method | `@Squish` | The **contract** an entry point has: name, typed parameters, record return type. An abstract `@Squish` method with nothing else is Stage A: every call goes to the LLM (F-ROUTE-02). |
| A method with a body | `@SquishImpl` | The **hardened path** (see the [vocabulary](ruby-reference.md#1-vocabulary)). It has the contract's parameters, optionally followed by a `Handoff<R>`. |
| A method | `@SquishWhen` | The routing predicate. Same parameters as the contract, returns `boolean`. |
| A method | `@SquishValidate` | `(R result, contract params...)`. Returns `String`, `List<String>`, or `boolean`. It can name a `field`. |
| A method | `@SquishFallback` | `(SquishlingException error, contract params...)`, returns `R`. |
| A method | `@SquishContext` | A no-argument accessor whose value is sent under `"context"`. |
| A method | `@SquishPurpose`, `@SquishAppend`, `@SquishSanitize`, `@SquishSquawk`, `@SquishInclude`, `@SquishCallId` | Callable forms of the matching setting. |

Each companion method binds to the unit's only `@Squish` method. A unit with several entry points names the target:
`@SquishWhen(of = "triage")`. The processor checks every binding and every signature, and it points at the
offending element.

**Rationale.**

1. *Why an abstract type, not a concrete class with annotations.* "No implementation" is a real Java state: an
   abstract method. The compiler already knows it, nothing is thrown and caught at runtime (guide section 5), and
   callers hold the abstract type, so a test can implement it by hand.
2. *Why the contract is separate from the code (and a concrete `@Squish` method is a compile error).* The contract
   is what callers see, and it never changes between stages. The code, which may need the injected `Handoff`, is
   a sibling. The Stage A to Stage B diff is therefore **purely additive**: no existing line changes, and callers
   never recompile against a different signature (P6). A flip from `abstract` to `default` would edit the contract
   line, and it could not carry a `Handoff` without changing the public signature.
3. *Why not `java.lang.reflect.Proxy`.* It cannot proxy abstract classes, it needs `-parameters` for wire names,
   it finds mistakes only at runtime, and it hides the call path from a debugger. It also makes Native Image
   harder. A generated class is plain code. (Proxies remain possible for the builder path.)
4. *Why not a builder-only API.* The builder cannot show a reader the contract, and it makes the schema an
   argument instead of a type. The builder is kept as a second front end onto the same `Definition` (below).

**Front ends and the Definition (P3).** There are two ways to produce the one `Definition`:

```text
@Squishling types --(processor)--> TicketTriager_Meta (Definition) + TicketTriager_Squished (code) --\
                                                                                                   >-- engine
Squishling.builder(...) ----------------------------------------------------- Definition ---------/
```

The processor emits the Definition as constants in a metadata class that does not touch the user's type, so
`verify()` can read it without running user code (INV-20). The engine sees only the Definition.

**Shared policy (inheritance, F-DECL-08).** A `@Squishling` type that has no `@Squish` method is a *policy base*. It is
never instantiated, and any unit can extend or implement it. The processor resolves the chain (superclass, then
interfaces in declaration order, then the type itself) and applies the F-LAYER rules at build time. It rejects two
interfaces at the same depth that declare the same setting with different values. At runtime the config layer
joins the chain (section 7).

```java
// A policy base: it has no @Squish method.
@Squishling(
        escalation = {
            @Step(model = "claude-haiku-4-5", attempts = 2),
            @Step(model = "claude-sonnet-5-5")
        },
        params = @Params(temperature = 0),
        squawkOn = SquawkOn.REJECTIONS)
public interface SupportPolicy {}
```

**Instance state for `squish_context` (F-DECL-06, INV-16).** Only **explicitly annotated accessors** are sent. Fields
are never read, and the processor refuses `@SquishContext` on a field. An accessor must have no parameters and a
non-`void` return type of plain data (section 9). The wire name is the accessor name in `snake_case`
(`customerTier()` is `customer_tier`) unless `@Wire` overrides it. Accessors are called on the caller's thread when
the call starts. A unit with state is an abstract class with a constructor, and the generated subclass repeats
its constructors. A stateless unit can be an interface. An interface unit that needs state gets it from DI: a Spring
bean's collaborators back its `@SquishContext` default methods, or the builder's `context("name", supplier)`.

## 3. Canonical example

The result types are shared by every stage.

```java
package com.example.support;

import dev.squishling.schema.Description;
import org.jspecify.annotations.Nullable;

/** The wire values are low, medium, and high. */
public enum Priority {
    LOW,
    MEDIUM,
    HIGH
}

/** A nullable component is an optional field: the key stays required, and its value may be null. */
public record Triage(
        Priority priority,
        String team,
        @Nullable @Description("Anything unusual, or null.") String note) {}
```

### Stage A: zero code

```java
@Squishling(
        purpose = "Assign a priority and a team to a support ticket.",
        escalation = {
            @Step(model = "claude-haiku-4-5", attempts = 2),
            @Step(model = "claude-sonnet-5-5")
        },
        params = @Params(temperature = 0),
        maxTotalOutputTokens = 25_000)
public abstract class TicketTriager {

    private final String customerTier;

    protected TicketTriager(String customerTier) {
        this.customerTier = customerTier;
    }

    // Instance state, sent with the arguments.
    @SquishContext
    String customerTier() {
        return customerTier;
    }

    // Abstract: every call goes to the LLM.
    @Squish
    public abstract Triage triage(String ticketText);

    @SquishValidate
    @Nullable String enterpriseNeverLow(Triage result, String ticketText) {
        return "enterprise".equals(customerTier) && result.priority() == Priority.LOW
                ? "enterprise tickets are never low"
                : null;
    }

    @SquishFallback
    Triage fallback(SquishlingException error, String ticketText) {
        return new Triage(Priority.MEDIUM, "support", null);
    }
}
```

```java
// The generated class; in practice a Spring bean.
TicketTriager triager = new TicketTriager_Squished("enterprise");
Triage result = triager.triage("Checkout is down");
Priority priority = result.priority(); // Priority.HIGH

Squished<Triage> detailed = Squishling.detailed(() -> triager.triage("Checkout is down"));
boolean viaModel = detailed.squished(); // true (P12)
```

### Stage B: hardened

The diff is **purely additive**. No existing line, annotation, or signature changes, and callers do not change.

```diff
 public abstract class TicketTriager {
+
+    private static final Pattern ROUTINE =
+            Pattern.compile("password reset|invoice copy", Pattern.CASE_INSENSITIVE);
+
     private final String customerTier;
     ...
     @Squish
     public abstract Triage triage(String ticketText);
+
+    @SquishWhen
+    boolean needsModel(String ticketText) {
+        return !ROUTINE.matcher(ticketText).find();
+    }
+
+    // Routine tickets, in Java.
+    @SquishImpl
+    Triage routine(String ticketText) {
+        return new Triage(Priority.LOW, "support", null);
+    }
```

Predicate true goes to the LLM, otherwise `routine` runs. With no `@SquishWhen`, `routine` always runs. `squished()`
is false on the code path. The returned record is still validated against the schema (INV-04).

### Handoff variant (`squish!`)

`Handoff<R>` is an injected parameter, never ambient. It exists only inside the `@SquishImpl` call it was
created for.

```java
public record Invoice(String invoiceNumber, double total) {}

@Squishling(
        purpose = "Extract the invoice number and total from a vendor document.",
        model = "claude-sonnet-5-5")
public interface InvoiceExtractor {

    @Squish
    Invoice extract(String vendor, String document);

    @SquishImpl
    default Invoice parseKnownFormat(String vendor, String document, Handoff<Invoice> handoff) {
        try {
            var parsed = VendorFormats.fetch(vendor).parse(document);
            return new Invoice(parsed.number(), parsed.total());
        } catch (VendorFormats.ParseException e) {
            // The exception goes to the model as its class and message only.
            return handoff.squish(
                    Overrides.appendToPurpose("The parser failed; the error is in the context.")
                            .context("parse_error", e));
        }
    }
}
```

```java
// A stateless interface unit.
InvoiceExtractor extractor = Squishling.create(InvoiceExtractor.class);
```

The declared form (F-ROUTE-04) is the same with no `try`: `@SquishRescue(value = VendorFormats.ParseException.class,
as = "parse_error", appendToPurpose = "...")` on the `@SquishImpl` method.

### The builder (dynamic cases)

The same Definition, built at runtime. Inputs are named, because there is no method to read names from.

```java
UnitFunction<Triage> triage =
        Squishling.builder("TicketTriager#triage")
                .purpose("Assign a priority and a team to a support ticket.")
                .input("ticket_text", String.class)
                .output(Triage.class)
                .escalation(Step.of("claude-haiku-4-5").attempts(2), Step.of("claude-sonnet-5-5"))
                .params(Params.temperature(0))
                .whenPredicate(in -> !ROUTINE.matcher(in.getString("ticket_text")).find())
                .implementation(in -> new Triage(Priority.LOW, "support", null))
                .build();
Triage result = triage.call(Inputs.of("ticket_text", "Checkout is down"));
```

`output` takes a `Class` token, or a `TypeRef<T>` for a generic result such as `List<Triage>`. The builder may not add
semantics the Definition cannot express (guide section 4). Its callbacks take an `Inputs` value, because there is no
method signature to type them.

## 4. Feature mapping

Tier is the tier **in this implementation**. "Same" means the reference tier. Every reshaped or dropped feature states why.

| ID | Java form | Tier | Notes |
|---|---|---|---|
| F-DECL-01 | `@Squishling` on an abstract class or interface; processor generates `X_Squished` | Core | Section 2. |
| F-DECL-02 | `@Squishling(purpose = …)` (text block); `@SquishPurpose String purpose()` for a callable; `Supplier<String>` in the builder | Core | Required for any LLM-capable method: processor error if none in the class, method, or chain. A javadoc is never the purpose (docs get stripped). |
| F-DECL-03 | The `@Squish` method's **return type**: a record, enum, sealed interface, or container. Raw schema: `@Squish(rawSchema = "classpath:/x.json")` returning `JsonValue` | Core (type), Extended (raw) | Section 5. The DSL block is replaced by the type (P4). |
| F-DECL-04 | Entry points are named by the author, so there is no default `call`. `Squishling.create(Unit.class)` replaces `Klass.call` for stateless units | Core, reshaped | Java has no class-level shorthand for an abstract type. The generated constructor serves stateful units. |
| F-DECL-05 | More `@Squish` methods, each with attributes (`purpose`, `model`, `escalation`, `provider`, `params`, `cache`, `harness`, `maxTotal*Tokens`, `squawk`, `squawkOn`, `appendToPurpose`, `apprenticeMode`, `callId`); companions bind by `of = …` | Core (basic keys), Extended (the rest) | `when`, `fallback`, `validate`, `sanitize` are companion methods with `of = …`, not attributes: a method body is not an annotation value. |
| F-DECL-06 | `@SquishContext` on a no-argument accessor | Core | Methods, never fields (INV-16). |
| F-DECL-07 | `@Squishling(...)` attributes; `SquishlingConfig` for global values | Core (basic), Extended (the rest) | |
| F-DECL-08 | Java inheritance. The processor resolves the chain; `super` calls inside `@SquishImpl` are ordinary calls | Core | One call (F-ROUTE-05). |
| F-DECL-09 | `appendToPurpose = {…}` attribute; `@SquishAppend` method; `@Squishling(inheritAppended = false)` drops inherited sections | Extended | Sections add down the chain: class, subclass, method, handoff. |
| F-DECL-10 | `@SquishAppendSource(Type.class)` or `(Type.class, method = "…")` | Extended | The **processor** reads the source text through `Filer` and embeds it as a constant. No runtime parser. |
| F-DECL-11 | The `@SquishImpl` method returns the record; the generated wrapper still validates it (INV-04) | Core | The typed return does not skip validation: the wrapper encodes the returned record to JSON and checks it (section 5). |
| F-DECL-12 | Not needed as a runtime feature. The processor refuses a clash instead | Ruby-only (concept kept: INV-19) | No open classes in Java. The generated subclass overrides only `@Squish` methods and adds no public member besides constructors. |
| F-ROUTE-01 | `@SquishWhen boolean m(contract params)` | Core | Called before the code, with the raw arguments. |
| F-ROUTE-02 | An **abstract** `@Squish` method with no `@SquishImpl` | Core, reshaped | `NotImplementedError` is not a routing signal. Throwing `UnsupportedOperationException` from code is an ordinary bug that propagates. Use `handoff.squish()` to give up on purpose. |
| F-ROUTE-03 | `Handoff<R> handoff` parameter of `@SquishImpl`; `handoff.squish(Overrides)` | Core, reshaped | Scope is enforced by type: a fallback has no `Handoff` parameter. A leaked handle fails at runtime (section 6). |
| F-ROUTE-04 | `@SquishRescue(value = …, as = …, …)` (repeatable) on the `@SquishImpl` method | Extended | Same refusals, checked by the processor (section 6). |
| F-ROUTE-05 | Internal routing frame; a call from the unit's own predicate, fallback, or purpose method runs the code | Core | Section 8. |
| F-ROUTE-06 | Wrapper validates the returned record against the schema | Core | A mismatch is `InvalidOutputException`. |
| F-ROUTE-07 | `Squished<T>` through `Squishling.detailed(...)` or a contract returning `Squished<T>` | Core, reshaped (P12) | The user's record stays clean. |
| F-ROUTE-08 | Stage A to Stage B is additive (section 3) | Core | A design goal this section's example proves. |
| F-LAYER-01 | `Definition.overlay`: first level with a model or escalation supplies all of it. `model` and `escalation` together in one annotation is a processor error and a runtime `ConfigurationException` | Core | |
| F-LAYER-02 | `Params` merge key by key; `Params.unset("k")` removes an inherited key | Core | Reserved keys refused (INV-18). |
| F-LAYER-03 | A `provider` is paired with the model at its level. `provider` with no model there is a processor error | Extended | |
| F-LAYER-04 | Per-setting resolution in `overlay` (harness, cache: first wins; budgets: limit by limit; squawk: per key; sanitizers: all) | Core / Extended | `-1` = inherit, `0` = lifted, for budgets in annotations; `OptionalLong` plus `Budget.LIFTED` in the builder. |
| F-LAYER-05 | `Overrides` has no method for schema, predicate, fallback, validator, or sanitizers | Core | The contract is enforced by absence. |
| F-LAYER-06 | Same list, resolved at build time for annotations and at startup for config | Core | |
| F-MODEL-01 | `model = …` is one attempt; `escalation = {@Step…}` is the list | Core | |
| F-MODEL-02 | `@Step(attempts = …)` | Core | Default 1. |
| F-MODEL-03 | `@Step(priority = …)`; `Step.priority(int)` | Extended | Give every step one or none (processor and `verify`). |
| F-MODEL-04 | `@Step(rotate = …)`; `Rotation` with `AtomicLong` per `Unit#method` | Extended | |
| F-MODEL-05 | `@Step(id = …)` plus `@SquishInclude("id") boolean m(contract params)` | Extended | A callable cannot be an annotation value. |
| F-MODEL-06 | `@Step(provider = …)` | Extended | |
| F-MODEL-07 | `@Step(adapter = …)` names a `config.adapters` entry | Extended | An unknown name is a `ConfigurationException` at call start. |
| F-MODEL-08 | `@Params(...)` per step, level, or config | Core | Typed keys plus `extra`. |
| F-MODEL-09 | `@Step(cache = …)` with `Cache.SYSTEM`, `REQUEST`, `OFF`; `CacheSpec` for scope and options | Extended | |
| F-MODEL-10 | `@Step(forwardRejected = …)` | Extended | Forwarded output is capped at 4,000 characters. |
| F-MODEL-11 | `@Step(retryTemperature = …)` | Extended | `NaN` = none. |
| F-MODEL-12 | Engine behavior (conversation semantics, `repeated`, rate-limit skip) | Core | Conformance fixtures cover it. |
| F-MODEL-13 | `SquishlingConfig.defaultModel` / `defaultEscalation` (setting one clears the other) | Core | |
| F-HARN-01 | `Harness.ESCALATION` (default) | Core | |
| F-HARN-02 | `Harness.SQUISHSUM` | Extended | Two virtual-thread requests (section 8). |
| F-HARN-03 | `Harness.JUDGED_SQUISHSUM`; `@Squish(judge = @Step(...), judgeInstructions = …)` | Extended | |
| F-HARN-04 | `judgeType = JudgeType.JUDGMENT`, `minConfidence` | Extended | Needs an adapter whose `judgments()` is true. |
| F-HARN-05 | `@SquishCompare boolean m(R a, R b, contract params)` | Extended | |
| F-HARN-06 | `interface Harness<O>`, written against `Run<R>` primitives; options are a record validated at declaration | Extended | |
| F-HARN-07 | `Harnesses.register(name, harness)`; `ConcurrentHashMap`; built-in names cannot be replaced | Extended | |
| F-HARN-08 | Every harness failure is `InvalidOutputException` or `LLMException` | Core | A harness returns a value its `Run` produced (INV-23). |
| F-SCHEMA-01 | Java types (section 5); constraints by annotation; `@Tuple` for `prefixItems` | Core (tuple Extended) | |
| F-SCHEMA-02 | Always strict; raw schemas checked by `SchemaStrictness` | Core | No `strict` switch exists to be set to false. |
| F-SCHEMA-03 | `Optional<T>` or a runtime-retained `@Nullable` gives `anyOf [T, null]` | Core | The key stays required. |
| F-SCHEMA-04 | Records, nested records, enums, sealed interfaces; a non-object return is a bare value (wrapped on the wire, F-SCHEMA-13); an undiscriminated raw union is `JsonValue` | Core | Sealed unions are typed (a Java gain). They get an injected `type` discriminator (F-SCHEMA-12). |
| F-SCHEMA-05 | The compiler refuses `hashCode`, `toString`, `getClass`, and others as record components. `squished` is not on the record at all | Core (concept), list is Ruby-only | P12 keeps the record clean. |
| F-SCHEMA-06 | Decoder maps integral JSON numbers (`3.0`, `1e3`) to integer types; `3.5` is invalid; out-of-range for `int` is invalid | Core | Numbers are parsed as `BigDecimal`. |
| F-SCHEMA-07 | `@Description` on components, types, enum constants | Core | Sent, never enforced. |
| F-SCHEMA-08 | `@SquishGiven` / `@SquishDependent` on the result type; local-only | Extended | Stripped from the request schema (`LOCAL_ONLY_KEYWORDS`). |
| F-SCHEMA-09 | `@Pattern` is ECMA-262; `EcmaPattern` checks and translates it at schema build | Core | Section 13. |
| F-SCHEMA-10 | `JsonValue` return plus `rawSchema`; `$ref` resolves only inside the schema | Extended | |
| F-SCHEMA-11 | See F-VALID-02 | Core | |
| F-SCHEMA-12 | The codec injects a required `type` string property (a one-value enum) into every branch of a sealed union; the value is the snake_case branch name, `@Wire` to rename | Core | Not a record component. A component named `type` is a `ConfigurationException` that says to rename its wire name with `@Wire`. Branch values must be distinct. |
| F-SCHEMA-13 | A non-object root (`boolean`, `String`, `List<T>`, a sealed union, …) is wrapped by the engine as `{"value": …}` and unwrapped after validation | Core | The adapter always receives an object root. Error paths are relative to the declared schema (see section 5). |
| F-VALID-01 | `@SquishValidate` method `(R, contract params)` | Core | Return `null`, `""`, empty list, or `true` to accept; `false` is a generic rejection. |
| F-VALID-02 | `@SquishValidate(field = "priority", describedAs = "…")` method `(ComponentType value, contract params)` | Core, reshaped | The record is shared and has no inputs, so the rule sits on the unit. Every failing field is reported with the field name as prefix. |
| F-VALID-03 | Validator messages have `source = VALIDATOR`, never `modelDerived` | Core | |
| F-VALID-04 | Exceptions from user methods propagate unwrapped | Core | |
| F-FAIL-01 | `SquishlingException` hierarchy (section 8) | Core | Testing errors are `AssertionError`s. |
| F-FAIL-02 | Engine behavior | Core | |
| F-FAIL-03 | `RateLimitException`; step skip; `retryAfter()` is a `Duration` or null | Core | The runtime never sleeps. |
| F-FAIL-04 | `ConfigurationException` | Core | |
| F-FAIL-05 | `RequestRejectedException` (`providerStatus()`, `providerCode()`) | Core | An overlong prompt is an `LLMException`. |
| F-FAIL-06 | `InvalidOutputException`; a fenced code block is accepted | Core | |
| F-FAIL-07 | `@SquishFallback` | Core | Its return is validated and typed, with `squished` false. It has no `Handoff` parameter. |
| F-FAIL-08 | `BudgetExhaustedException` | Core | |
| F-FAIL-09 | Messages carry paths and positions only; at most 20 details | Core | |
| F-FAIL-10 | `InvalidOutputException.errorDetails()` with `Source` enum | Core | |
| F-FAIL-11 | `getCause()` is set only by adapters, as a `ProviderFailure` stand-in | Core | `keepCause(true)` on the adapter opts into the original. |
| F-FAIL-12 | `FinishReason` enum; `truncated()` | Core | |
| F-FAIL-13 | `DisagreementException.candidates()` | Extended | |
| F-INPUT-01 | Plain-data normalizer (section 9) | Core | `Squishable.toSquishling()` is the opt-in hook; `config.converter(Class, Function)` covers types you cannot edit. |
| F-INPUT-02 | `Payload.build`: normalize, sanitize, serialize | Core (normalize, serialize), Extended (sanitize) | |
| F-INPUT-03 | `@SquishSanitize`, `@Squishling(sanitize = …)` and `config.sanitizer` | Extended | Nodes only, never keys. |
| F-INPUT-04 | `Image`, `Document` values, plus recognition of `Path`, `InputStream`, signed `byte[]`, image `URI` | Extended | Explicit types replace Ruby duck typing. |
| F-INPUT-05 | `maxFiles` (20), `maxFileBytes` (20 MB), `maxTotalFileBytes` (100 MB) | Extended | |
| F-INPUT-06 | `@SquishContext` and `Overrides.context(...)` only | Core | |
| F-OBS-01 | `Squawk` functional interface taking a `Report` record-like value | Core | One typed parameter replaces keyword introspection. |
| F-OBS-02 | `SquawkOn` enum, `EnumSet` | Core | |
| F-OBS-03 | Stopped-call report from `Invoker` | Core | |
| F-OBS-04 | UUID `callId`; `Squishling.withCallId(id, fn)`; `@SquishCallId` | Core (generated), Extended (supplied) | |
| F-OBS-05 | `OuterLoopAgent` plus **capability interfaces** (`ReportSink`, `RejectionSink`, …) | Extended | An agent gets output only if it implements `ReportSink` (INV-22). |
| F-OBS-06 | `System.Logger` | Core | Bridges to SLF4J without a dependency (section 10). |
| F-OBS-07 | `Usage` record | Core | |
| F-APPR-01 | `@Squish(apprenticeMode = @Apprentice(...))` plus `@SquishCompare`, `@SquishKey` methods | Extended | |
| F-APPR-02 | `Outcome` enum | Extended | |
| F-APPR-03 | `ApprenticeRunner.INLINE`, `THREAD` (a bounded virtual-thread executor), or an `Executor`; `Apprentice.drain()` | Extended | |
| F-APPR-04 | `Squishling.recordOutcome(...)` | Extended | |
| F-EXP-01 | `@SquishExperiment(...)` with `@Challenger`, `@Hypothesis`, `@Window` | Extended | |
| F-EXP-02 | `Assignment`: SHA-256 of key and unit into 10,000 buckets | Extended | Bucket hash and fingerprint digest are defined in the reference (F-EXP-02). Callables fingerprint by definition site, which is implementation-local. |
| F-EXP-03 | `@Challenger` attributes plus `@SquishChallengerImpl` and `@SquishChallengerArgument` methods; `@OutputOverride` | Extended | |
| F-EXP-04 | `revertOn = {…}` | Extended | |
| F-EXP-05 | `@Window(startsAt, endsAt)`, `ExperimentGate`, `config.experimentsEnabled` | Extended | |
| F-ADAPT-01 | `interface Adapter { Response complete(Request) }` plus `default` optional hooks | Core | |
| F-ADAPT-02 | `Adapter.httpFailure(...)`, `contextLength(...)` | Core | |
| F-ADAPT-03 | `Adapters.register(name, provider)`; built-ins register by `ServiceLoader` like any other | Core | |
| F-ADAPT-04 | `Candidates.of("openai", "gateway")` | Extended | |
| F-ADAPT-05 | `SQUISHLING_ADAPTER` env or `-Dsquishling.adapter` | Extended | Read at resolution, never at class load. |
| F-ADAPT-06 | `Secret` | Core | Section 8. |
| F-ADAPT-07 | `OpenAICompatibleAdapter` in core on `java.net.http` | Core | The only provider adapter in the initial scope, built and maintained with this implementation. Section 13. |
| F-ADAPT-08 | Ecosystem adapter (Spring AI or LangChain4j candidates) | Extended | Later, optional, on demand, with no commitment. No artifact is named or shipped in the initial scope. Section 13. |
| F-CONF-01 | Immutable `SquishlingConfig` built by `Squishling.configure(c -> …)` | Core (basic), Extended (rest) | A `SquishlingRuntime` is the DI-friendly form. |
| F-CONF-02 | `apprenticeEnabled`, `experimentsEnabled` | Extended | |
| F-TEST-01 | `ScriptedAdapter` (real `Adapter`), in `squishling-testing` | Core | |
| F-TEST-02 | `Failure` enum (`SERVER_ERROR`, `OVERLOADED`, `TIMEOUT`, `CONTEXT_LENGTH`, `RATE_LIMIT`, `BAD_REQUEST`, `UNAUTHORIZED`, `FORBIDDEN`) | Core | |
| F-TEST-03 | `adapter.requests()`, `conversations()`, `requestsFor(...)` | Core | |
| F-TEST-04 | `Testing.assertNoLlmCall`, `assertLlmCalls`, `forbidProviderCalls` | Core | |
| F-TEST-05 | Implement the abstract unit by hand, or `Testing.result(Class, Map)` and `Testing.error(...)` | Core | |
| F-TEST-06 | `Testing.validate`, `fallbackFor`, `preview`, `validReplyFor`, `invalidReplyFor` | Core | |
| F-TEST-07 | `withApprentice`, `captureApprentice`, `withChallenger`, `withChampion`, `step(arm = …)` | Extended | |
| F-VERIFY-01 | `Squishling.verify()` and `verifyOrThrow()` | Core | |
| F-VERIFY-02 | The annotation processor's compile errors, plus a JUnit helper `SquishlingAssertions.assertValid()` | Core | The concept is "a CI-runnable check". |
| F-CONC-01 | Section 8 | Core (rule), Extended (samples) | |

## 5. Schema and typed results

**One derivation, both front ends.** `SchemaDeriver` in core reads records, enums, and sealed hierarchies through
reflection (`getRecordComponents`, `getPermittedSubclasses`, generic component types, runtime-retained annotations) and
produces the strict JSON Schema and a codec. Generic information survives on record components, so `List<Triage>` needs
no token. Only the builder needs one, for a top-level `List<Triage>` result (`TypeRef<List<Triage>>`).
The processor does not derive a second copy. It runs **admissibility checks** (the refusal table below) over the same
`TypeRules` table, using `javax.lang.model`, so a bad type is a compile error. The full derivation runs at
`verify()` and at first use.

| Java type | JSON Schema |
|---|---|
| `String` | `{"type":"string"}` |
| `boolean`, `Boolean` | `{"type":"boolean"}` |
| `int`, `long`, `short`, `byte`, boxed forms, `BigInteger` | `{"type":"integer"}` |
| `double`, `float`, `BigDecimal` | `{"type":"number"}` |
| `enum` | `{"type":"string","enum":[wire names]}` |
| `record` | `{"type":"object","properties":{…},"required":[all],"additionalProperties":false}` |
| `List<T>`, `T[]` | `{"type":"array","items":T}`; `Set<T>` in a result is refused (use a list: the reference has no `uniqueItems`) |
| `Optional<T>`, `@Nullable T` | `{"anyOf":[T,{"type":"null"}]}`; the key stays required |
| `sealed interface` of records | `{"anyOf":[branch…]}`; each branch gets a required `type` constant (F-SCHEMA-12) |
| `Instant`, `LocalDate`, `OffsetDateTime`, `UUID` | `string` with `format` (`date-time`, `date`, `date-time`, `uuid`); decoded with the strict `java.time` and `UUID` parsers |
| `@Tuple record` | `array` with `prefixItems`, in component order |

**Nullability.** A component is optional when its type is `Optional<T>`, or when it carries a **runtime-retained**
annotation named `Nullable` on the component or its type use (JSpecify's qualifies). A `Nullable` with `CLASS` retention
(JetBrains, some others) is invisible to reflection, so the processor rejects it on a result component with a message
that names the fix. Primitives and unannotated references are non-null: the schema forbids `null`, and a `null`
reply for them is invalid output. `Optional` stays a legal component type because this is a wire shape, not
a domain model.

**Nesting and recursion.** A nested record is inlined unless it is used more than once or is recursive, and then it
goes to `$defs` and is referenced with `$ref`. Names are the simple name, with the qualified name on a clash.
`record Node(String name, List<Node> children)` works (recursion through `items`). A cycle through a pure alias is
impossible with records.

**Unions.** A sealed interface whose permitted types are all records becomes `anyOf`. Decoding needs to
know the branch, so the deriver injects a required string `type` property into each branch (a constant: the
subtype's snake_case name, `@Wire` to rename the value). The property is always named `type` (F-SCHEMA-12), so every implementation derives
the same union schema. It is not a record component, because the codec adds and removes it. Branch values must be distinct, and a branch with a
component whose wire name is `type` is a `ConfigurationException` that says to rename that component with `@Wire`.

**Non-object roots (F-SCHEMA-13).** A method that returns a `boolean`, `String`, number, `List<T>`, or a sealed union has a root that
providers refuse in strict mode. The engine wraps the derived schema as `{"type":"object","properties":{"value":<schema>},"required":["value"],"additionalProperties":false}`,
validates the reply, and unwraps `value` before returning, so the caller still gets a bare `Boolean` or `List<T>`. The adapter never sees a
non-object root, and a validation error path is reported against the declared schema, with no `/value` prefix.

**Descriptions and constraints (annotations in `dev.squishling.schema`).** `@Description`, `@Pattern`, `@MinLength`,
`@MaxLength`, `@Minimum`, `@Maximum`, `@ExclusiveMinimum`, `@ExclusiveMaximum`, `@MultipleOf`, `@MinItems`, `@MaxItems`.
Each has an applicable type, and the processor refuses a mismatch (`@MinLength` on an `int`). The optional
`squishling-jakarta-validation` package maps `@Size`, `@Min`, `@Max`, `@NotBlank`, and `@Pattern` from Jakarta Bean
Validation, after re-checking that a `@Pattern` regexp is ECMA-262 safe (Jakarta's `@Pattern` is Java syntax).

**Wire names (P11).** The wire name is the declared name in `snake_case`: `ticketText` is `ticket_text`, `HTTPStatus` is
`http_status`, enum `IN_PROGRESS` is `in_progress`. `@Wire("x")` overrides it on components, enum constants,
parameters, accessors, and subtypes. Two members with the same wire name are a compile error and a derivation error.
Record component names come from the class file (no `-parameters`), and method parameter names come from the
processor.

**Refused (INV-01).** Each is a `ConfigurationException` naming JSON paths and types, never values, and a processor error
where it can be seen at compile time:

| Refused | Why / what to use |
|---|---|
| `Map<K,V>`, `Object`, raw types, wildcards, unresolved type variables | A free-form object cannot satisfy "every key required, no additional properties". Use a record, or a `List` of key/value records. |
| Non-record classes, non-sealed interfaces, abstract classes | The deriver cannot enumerate the members. |
| A sealed interface with a non-record branch | Cannot carry a `type` discriminator (F-SCHEMA-12 covers object branches), so it is refused. |
| `char`, `java.util.Date`, `Calendar` | No faithful JSON form. Use `String`, `Instant`, or `LocalDate`. |
| `strict = false` | There is no such switch. A raw schema that is not strict fails `SchemaStrictness` at build. |
| A `@Pattern` using Java-only syntax (possessive quantifiers, atomic groups, inline flags, `\A`, `\Z`, `\h`, POSIX classes, `\Q..\E`) | INV-05; `EcmaPattern` names the schema path. |
| Jackson, Gson, or JAXB annotations | Ignored on purpose. The processor warns, because the wire name would differ from the author's expectation. |

**Hand-built values (INV-04).** Results from every path are *encoded* to a JSON tree by the same codec and validated
against the same schema, then handed back as the caller's own record instance (LLM results are decoded into
immutable records with `List.copyOf` collections). A record built with a `null` in a non-null component, or an `int`
outside a constraint, is an `InvalidOutputException`. This is the "typed return does not skip validation" rule.

**Record constructors.** A compact constructor that throws is user code. Its exception propagates unwrapped
(INV-08), including when it fires while decoding a model reply. Put model-output rules in `@SquishValidate`.

**Metadata (P12).** The default entry point returns `T`. A sibling returns `Squished<T>`, a final class (not a record,
so bean serializers do not walk it) holding `value()`, `squished()`, `callId()`, `requestId()`, `usage()`, and
`model()`. Two forms:

1. `Squishling.detailed(Supplier<T>)` runs any unit call inside an observation scope, so the first squished call
   started in the block fills it (the same claim rule as `withCallId`).
2. A contract may itself return `Squished<T>`. The schema comes from `T`, and the type stays a single form per method.

## 6. Routing and handoff

The generated `triage(...)` is a thin call into one engine entry point. It never contains routing logic.

```text
call triage(args)
 1. frame = Routing.current(unit, method)    // internal; a ThreadLocal on Java 21
 2. if the call is inside this method's own predicate, fallback, or purpose:
      run @SquishImpl directly (F-ROUTE-05)
 3. if there is no @SquishImpl: LLM path (F-ROUTE-02)
 4. else if @SquishWhen(args): LLM path with the raw args (F-ROUTE-01)
 5. else run @SquishImpl(args, handoff), which gets the args as passed (no payload is built):
      handoff.squish(o)      -> LLM path with Overrides o (F-ROUTE-03)
      throws a declared rescue -> handoff as if squish(), with the error as context (F-ROUTE-04)
      returns R              -> validate (INV-04), squished = false
 LLM path (every "LLM path" above): first build the Payload on the caller's thread
      (normalize, sanitize, serialize; INV-14; F-INPUT-03), then run the harness.
      Only this path can raise InputRejectedError.
 6. LLM path failure (InvalidOutput, LLM): @SquishFallback(error, args), then validate
      with squished = false
```

- **Predicate.** It runs before the code and sees the raw arguments (F-INPUT-03). It is decided once, and it is a
  plain method, so a unit test calls it directly.
- **No implementation** is the abstract state. The processor emits `null` for the code slot. Nothing is thrown.
- **Handoff.** `Handoff<R>` is created per `@SquishImpl` invocation and holds an `open` flag that is cleared in a
  `finally` block. `squish()` and `squish(Overrides)` return `R`. Calling it after the method returned, from another
  thread, a second time after the first handoff returned, or while a fallback runs throws `ConfigurationException`.
  (A fallback has no `Handoff` parameter anyway, so a handle can only reach it by being smuggled.) `Overrides`
  offers `purpose`, `appendToPurpose`, `context`, `model`, `escalation`, `provider`, `params`, `cache`, `harness`, and
  budgets, and has **no** method for the schema, predicate, fallback, validator, or sanitizers (F-LAYER-05).
- **Rescue.** `@SquishRescue` refuses at compile time any `SquishlingException`, `Error`, `Throwable`, `InterruptedException`,
  and `CancelledException` (cancellation must never become an LLM call). It accepts checked and unchecked
  `Exception` subclasses, and it catches them only while `@SquishImpl` runs. The first match wins, a subclass's
  declarations come before the parent's, and the rescued error goes to the provider as class and message.
- **Inner calls (F-ROUTE-05).** A call from a unit's own predicate, fallback, or `@SquishPurpose` re-enters the same
  method and runs the code. A recursive call from the code is routed independently. A user subclass whose `@SquishImpl`
  calls `super.routine(...)` is an ordinary Java call and counts as one.
- **`squished()`** is true only when a model produced the result.

## 7. Escalation, harness, params and cache

```java
public record Step(
        String model,
        int attempts,
        OptionalInt priority,
        @Nullable Boolean rotate,
        @Nullable String id,
        @Nullable String provider,
        @Nullable String adapter,
        @Nullable Params params,
        @Nullable CacheSpec cache,
        @Nullable Boolean forwardRejected,
        @Nullable Double retryTemperature) {

    // A bare model name is a shorthand.
    public static Step of(String model) {
        // ...
    }

    // Wither-style builder methods.
    public Step attempts(int attempts) {
        // ...
    }
}
```

- **Annotations and records are two spellings of the same `Step`.** `@Step` mirrors the record. The builder takes
  `Step` values, and the processor lowers `@Step` into `Step` literals in the metadata.
- **Params** is a record of typed keys (`temperature`, `maxOutputTokens`, `thinking`) plus an `extra` map of
  `JsonValue`s for provider keys. In an annotation: `@Params(temperature = 0, extra = @Extra(key = "top_k", json = "40"))`.
  `Params.RESERVED` (`model`, `messages`, the structured-output keys, `tools`, `stream`, and `cache_control` for
  adapters that own caching) is refused at the processor and at `Params` construction (INV-18).
- **Cache** is `Cache.SYSTEM` (the default, INV-17), `REQUEST`, or `OFF`, with `CacheSpec` for scope and provider options.
  `scope` is Squishling's key and never reaches a provider.
- **Harness** is the enum `Harness { ESCALATION, SQUISHSUM, JUDGED_SQUISHSUM }`. A custom harness is a registered
  name with an options record validated at declaration.
- **Budgets** use `long` with `-1` (inherit) and `0` (lifted) in annotations. They are tallied by the call's
  `LLMClient` behind a lock and checked before each request (INV-07).
- **Layering** is one `Definition.overlay(Definition)`. The order is `Overrides` (handoff or rescue) over
  `@Squish` over the class chain (subclass first) over `SquishlingConfig` over the adapter default. Replace for
  model, escalation, and harness, merge for params, limit by limit for budgets, and per key for squawk.
- **Model names that vary by environment.** Annotation values are constants, so a step may use `model = "${triage.model}"`.
  A `ModelAliases` map in config (or the Spring `Environment` through the starter) resolves it when the Definition is built.
  An unresolved alias is a `ConfigurationException` at `verify()`.
- **Config.** `Squishling.configure(c -> c.adapter(...).defaultModel("..."))` builds an immutable `SquishlingConfig`
  and installs it as the process default (once; a second call is allowed only through `Testing.reset()`). The DI form
  is `SquishlingRuntime.of(config)`, and `runtime.create(Unit.class)`. Generated constructors take an optional runtime.

## 8. Errors and async/cancellation/threads

```text
SquishlingException  (extends RuntimeException)
├── ConfigurationException
│   ├── RequestRejectedException   providerStatus(), providerCode()
│   ├── VerificationException      report(), problems()
│   └── MissingDependencyException the adapter's library is not on the classpath
├── InputRejectedException         rejections(): path + message
├── InvalidOutputException         errors(), errorDetails(), raw(), attempts(), models(), finishReason(), truncated()
│   ├── DisagreementException      candidates(), verdict(), reason()
│   └── BudgetExhaustedException   limit(), max(), used()
├── LLMException
│   └── RateLimitException         retryAfter()
└── CancelledException             (Java addition, see below)
```

- **Unchecked.** Every exception is a `RuntimeException`. User exceptions (code, validators, callbacks, record
  constructors) are never wrapped (INV-08). A user's *checked* exception from `@SquishImpl` is declared on that method and
  reaches the caller unchanged: the generated override declares the same `throws` clause.
- **Accessors are not `getX`.** `raw()`, not `getRaw()`, and the fields are `private final transient`. Jackson,
  Gson, and Logback's exception serializers walk getters and non-transient fields, so this keeps model output and
  provider detail from leaking through a JSON log encoder (INV-09, INV-27).
- **`getMessage()`** carries a class name, an HTTP status, JSON paths, and parse positions, never a provider message
  or a response.
- **`CancelledException`** is a Java-only leaf directly under the base. Interruption is a Java concept with no Ruby
  twin, and it must be absorbed by neither a fallback nor an escalation. Hence it is not an `LLMException`.
- **Results by exception** is the default. A `Result`-style API is not provided (open question 5).
- **Test errors** (`UnscriptedRequestError`, `ProviderCallError`, `SetupError`) extend `AssertionError`, not
  `SquishlingException`, so a fallback and a `catch (Exception)` cannot hide them (INV-25).

**`Secret`.** A final class (not a record) wrapping a `transient char[]`. Its `toString()` is `Secret[REDACTED]`; it is not
`Serializable`; its `equals` is identity; and `reveal()` is the one reader (adapters only). Adapters keep keys and
key-bearing headers in `Secret`s, so no serializer, log pattern, or `toString` can emit them.

**Async.** The API is **synchronous and blocking**, which is the Java 21 norm because virtual threads make a blocked
call cheap. A caller who wants concurrency submits to an executor (`Executors.newVirtualThreadPerTaskExecutor()`).
A callback then runs on the thread that made the call. No `CompletableFuture` API ships in core. A reactive bridge
(`Mono`) is an Extended optional package.

**Threads (INV-21, F-CONC-01).** The guarantee is: *only provider requests of `samples` run on worker threads, and
parsing, validation, `compare`, and every user callback run on the caller's thread.* The mechanism is one virtual-thread
executor per runtime. The `Run` submits the request lambdas and joins their `Future`s on the caller's thread. Routing
state lives in an internal `Routing` holder. On Java 21–24 it is a `ThreadLocal` saved and restored in `finally`.
`ScopedValue` is **preview before Java 25**, and a library must not require `--enable-preview`, so a multi-release
JAR *may* swap in `ScopedValue` on 25+ (optional, see open question 7). The adapter carries MDC or OpenTelemetry context to workers through
`captureContext()`, which returns a `ContextCarrier` that wraps a `Callable`. Virtual-thread rules: no blocking inside
`synchronized` (Java 21 pins the carrier thread), so shared caches use `ConcurrentHashMap` and `ReentrantLock`.
Rotation counts are `AtomicLong`s, and `Definition` is immutable records.

**Cancellation.** `Thread.interrupt()` and `Future.cancel(true)` are the signals. The runtime checks the interrupt flag
before each request. `java.net.http` aborts an in-flight `send` on interrupt. The runtime then restores the flag and
throws `CancelledException` with the `InterruptedException` as its cause, interrupting any sample workers. A cancelled
call leaves nothing inconsistent: the token tally belongs to the call and dies with it, and the rotation counter
was bumped when the call started and is never rolled back (it counts started calls). An apprentice job submitted
before cancellation still runs, and `Apprentice.drain()` waits for it. A call deadline is `Future.get(timeout)` and
cancel (or the adapter's `totalTimeout`). Structured-concurrency deadlines are not used until `StructuredTaskScope` is final.

## 9. Inputs and files

**One pipeline, built on the caller's thread (INV-14).**

1. **Normalize.** Arguments (named by the processor) and `@SquishContext` values become a tree of plain data. Accepted:
   strings, boxed primitives, `BigDecimal`, `BigInteger`, enums (wire name), `java.time` values, `UUID`, `Optional`,
   arrays and `Collection`s, `Map<String,?>`, **records** (each component, by wire name), `Throwable` (class and message
   only), `Image`, `Document`, and anything implementing `Squishable { Object toSquishling(); }`, which wins over
   everything but `String`, `Image`, and `Document`. A type you cannot edit uses `config.converter(Customer.class, c -> Map.of(...))`.
   Anything else (a JPA entity, a POJO) is a `ConfigurationException` naming the class (INV-16). Nesting deeper than
   about 100 levels is an `InputRejectedException`.
2. **Sanitize.** `@SquishSanitize Object sanitize(Object value, JsonPath path, Reject reject)` is offered every data node,
   parents first, and its return replaces the node. Levels run in order: config, class chain, method. None can be
   switched off, and `Overrides` cannot bypass them. Keys are never offered.
3. **Serialize.** Files become `{"attached_image": N}` and `{"attached_document": N}` placeholders (numbered by kind and
   deduplicated by content) plus content parts. Files no adapter sends, or over a limit, are refused.

Every refusal is one `InputRejectedException` whose `rejections()` lists a path and a message for each problem. Only
identifier-shaped record component names appear in a path. Map keys are shown as `[key]`, and no value, byte, file
name, or URL is ever quoted.

**Files.** `Image` and `Document` are final classes, **not records**, so a bean or record serializer never walks them:

```java
Image receipt = Image.fromPath(Path.of("receipt.png"));
// The URL is never downloaded.
Image photo = Image.fromUrl(URI.create("https://example.com/a.png"), "image/png");
Document contract = Document.fromPath(Path.of("contract.pdf"));
Document scan = Document.fromBytes(bytes, "application/pdf");
```

The bytes are held in a `transient` field behind a package-private holder, and `toString()` reads
`Image[image/png, 18204 bytes]`. They have no `getData()` and are not `Serializable`. Adapters read them through
`readOnlyData()` (a read-only `ByteBuffer`) or `dataUri()` (INV-15). Recognized without wrapping: `Path`, `InputStream`,
`byte[]` with a known signature (PNG, JPEG, GIF, WebP, PDF), and an image-extension `URI`. A plain `String` is never read
as a file. Sizes are checked before reading where known, and at most one byte past the limit is read from a stream.
Spring's `MultipartFile` is recognized by the starter's converter.

**Wire format.** The system prompt and the user message follow reference section 15 exactly:
`{"arguments":{"ticket_text":"…"},"context":{"customer_tier":"enterprise"}}`, with `context` omitted when empty.

## 10. Observability

- **`squawk`.** `@SquishSquawk void m(Report r)` (or `Squawk` in the builder or config). `Report` is a final class with
  `output()` (raw text or null), `error()` (null when accepted), and `metadata()`: `label`, `attempt`, `attempts`,
  `finalAttempt`, `repeated`, `model`, `provider`, `params`, `input` (the sanitized payload), `usage`, `finishReason`,
  `role`, `sample`, `stopped`, `callId`, `apprentice`, and the experiment tags. It runs inline, and its exceptions
  propagate. `Report.toString()` shows only the label and attempt, because a record's generated `toString` would print the
  raw output into a log. `SquawkOn` (`ALL`, `REJECTIONS`, `RETRIES`, `FINAL`) is an `EnumSet`, and it resolves
  independently of the hook. A budget or disagreement stop sends one final report, tracked by identity on the exception, so
  a nested squished call passes it through once (INV-13).
- **Ids.** UUID `callId`, and `"<callId>.<n>"` per request from an `AtomicInteger`. `Squishling.withCallId(id, handle -> …)`
  claims the id for the first squished call in the block. `@SquishCallId` names an input or computes one.
  The id goes to agents, squawk, and reports, never to the provider (INV-12).
- **Outer-loop agent (F-OBS-05, INV-22).** The core interface is only `Usage around(Call call, Proceed request)`. Every other
  hook is a **separate capability interface**: `ReportSink`, `RejectionSink`, `ApprenticeSink`, `OutcomeSink`,
  `ExperimentObserver`, `ExperimentGate`. The runtime uses `instanceof`, so an agent receives output only by
  implementing `ReportSink`, which is the "defines `report` on purpose" rule made a type. `Call` and `Usage` hold no input or output.
- **Logging** uses `System.Logger` (JDK 9+), so core has no logging dependency. It logs a debug line when a call routes to the
  LLM and warnings on escalation and fallback, and never the response. `slf4j-jdk-platform-logging` or `log4j-jpl` routes it
  to SLF4J or Log4j 2 with one build line. Config takes a `System.Logger` if the app wants another name.
- **`squishling-slf4j` (optional).** Puts `squishling.call_id` and the request id in the MDC for a call and carries the MDC to sample
  workers through `captureContext()`.
- **`squishling-opentelemetry` (optional, later).** An observability package, not an adapter: an `OuterLoopAgent` that opens one span per provider request with
  `gen_ai.*` attributes (model, provider, token usage, finish reason, call and request ids) and records token and
  latency histograms. It never records prompts or outputs. Context reaches worker threads through `captureContext()`.
- **`squishling-coolhand` (optional, Extended).** The Coolhand outer-loop agent, failsafe like the Ruby one: each feature of the
  Coolhand client is detected before use, and a failure inside it is logged by class and never raised.

## 11. Testing

`squishling-testing` is a separate artifact with **no dependency beyond core** and no test framework. Core never
loads it (INV-25). It contains `ScriptedAdapter`, a real `Adapter` registered through the same `Adapters` registry.

```java
@Test
void routineTicketsNeverCallTheModel() {
    // Sets the scripted adapter on the test runtime.
    ScriptedAdapter.install();
    var triager = new TicketTriager_Squished("free");

    Testing.assertNoLlmCall(
            () -> assertThat(triager.triage("password reset").priority()).isEqualTo(Priority.LOW));
}

@Test
void escalatesPastARateLimit() {
    var llm = ScriptedAdapter.install();
    llm.script(
            script -> {
                script.step(1).fail(Failure.RATE_LIMIT.retryAfter(Duration.ofSeconds(30)));
                // A record reply is encoded by the real codec.
                script.step(2).reply(new Triage(Priority.HIGH, "api", null));
            });

    var result = new TicketTriager_Squished("enterprise").triage("API is down");

    assertThat(result.priority()).isEqualTo(Priority.HIGH);
    assertThat(llm.requests().get(1).model()).isEqualTo("claude-sonnet-5-5");
}
```

- **Replies** are a record, a `Map`, a JSON `String`, `null`, an exception, a `Reply` (model and usage), or `fail(Failure)`.
  Rules select by step, model, provider, adapter, attempt, sample, judge, apprentice, or arm. An unscripted request throws
  `UnscriptedRequestError`.
- **Inspection.** `Request` exposes the arguments, context, images, documents, system prompt, schema, step, role, sample,
  attempt, conversation, errors, and the forwarded output.
- **Guards.** `Testing.forbidProviderCalls()` for a suite, and `assertNoLlmCall` / `assertLlmCalls(n, …)` for a block.
- **Stand-ins for callers.** The unit is an interface or abstract class, so a plain hand-written fake is natural.
  `Testing.result(Triage.class, Map.of(...))` builds a schema-checked record, and `Testing.error(...)` builds a real
  exception class (the real constructors are package-private).
- **Offline helpers.** `Testing.validate(unit, "triage", result, args)`, `fallbackFor`, `preview` (the system prompt, the
  user-message JSON, and the schema, with no request), `validReplyFor`, and `invalidReplyFor`.
- **`squishling-junit5` (optional).** `@ExtendWith(SquishlingExtension.class)` (or `@SquishlingTest`) injects a fresh
  `ScriptedAdapter`, forbids real calls, and resets state after each test through `Testing.reset()`. It auto-registers
  from `junit-platform.properties` for a whole-suite guard.
- No mocking library is needed. A Mockito or AssertJ user is not blocked, and neither is required.

## 12. Verification

**Runtime: `Squishling.verify()`** returns a `VerificationReport` (`problems()`, `warnings()`) and `verifyOrThrow()` throws
`VerificationException`. It makes no request and runs none of the unit's code: it finds units from the processor's
`META-INF/squishling/units` index files (`ClassLoader.getResources`), loads each `_Meta` class **without initializing the
user's type**, and reads the Definition. It builds each schema, checks strictness and patterns, and checks the resolved
escalation (step priorities all-or-none, `provider` pairing, aliases, reserved params), harnesses and adapters (it builds
adapters and asks `available()`, resolved without `Testing`'s override), `call_id` bindings, and
experiment/apprentice exclusivity. It collects every problem. Result types are loaded for reflection, so their static
initializers (enum constants) run. That is the one stated limit on "runs no user code" (INV-20).

**Build time: processor errors** are reported through `Messager` against the offending element:

| Check | Error |
|---|---|
| A `@Squish` method that is concrete, `final`, `private`, or `static` | Put code in a `@SquishImpl` method. |
| A companion method that binds to no `@Squish` method, or to an ambiguous one | Name it with `of = …`. |
| A companion with the wrong parameters or return type | Shows the expected signature. |
| `@SquishFallback` with a `Handoff` parameter | A fallback cannot hand off (F-ROUTE-03). |
| `model` and `escalation` both declared; `provider` without `model` | F-LAYER-01, F-LAYER-03. |
| A return type outside the section 5 table, or a refused member | INV-01, with the JSON path. |
| `@Pattern` with non-ECMA syntax | INV-05. |
| A `Nullable` annotation with `CLASS` retention on a result component | Section 5. |
| `@SquishContext` on a field, or an accessor with parameters or a `void` return | INV-16. |
| Duplicate wire names, a non-unique `@Step(id)`, a bad `@SquishRescue` class | |
| An LLM-capable method with no purpose | F-DECL-02. |
| `apprenticeMode` and `@SquishExperiment` on one method | F-EXP-01. |

Compile-time checks are a **bonus**, not a replacement: units built by the builder, Spring-registered beans, and
config-dependent settings still need `verify()`. CI runs `SquishlingAssertions.assertValid()` (JUnit) as the `verify` hook.

## 13. Packaging and ecosystem

**Minimum Java 21** (LTS), compiled with `--release 21`, and tested on 21 and 25. Java 21 gives records, sealed types, pattern-matching
`switch`, and final virtual threads, and no preview API is used. Core ships a `module-info.java` (`dev.squishling`) and also works
on the classpath. An optional multi-release `META-INF/versions/25` may swap the routing holder to `ScopedValue` (open question 7).

**JSON and the validator: the decision.** The JDK has **no public JSON API**, so *something* must parse model replies and write
inputs. Jackson is the usual answer, and it is rejected for core for three reasons. (1) The Jackson 2 (`com.fasterxml`) and
Jackson 3 (`tools.jackson`) package split means a core that needs one breaks half of the apps. (2) `databind`'s defaults are
coercive (`"3"` to `3`, unknown properties), which fights strictness (INV-01, INV-05), so the codec would be hand-written anyway.
(3) The codec only needs a tree, a parser, and a writer. Core therefore ships a **small in-house JSON tree, parser, and writer**
(`dev.squishling.json`, RFC 8259 strict, `BigDecimal` numbers, depth and size caps, duplicate keys refused, no comments),
verified by the JSONTestSuite corpus and fuzzing in the conformance repo. That is hand-written parsing code, and the cost is
accepted because it is simple and fully testable.

A JSON Schema validator is the case the guide names: hand-rolling it is a larger risk than the dependency. Core therefore requires
**one third-party library, a JSON Schema 2020-12 validator**, behind an internal `SchemaValidator` seam (not public API).
The requirements are `$ref`/`$defs`, `anyOf`, `prefixItems`, `if/then/else`, `dependentRequired/Schemas`, and a pluggable `pattern`
evaluator, so that `pattern` is ECMA-262 (`EcmaPattern`, below). The leading candidate is `dev.harrel:json-schema`, which has a
small footprint and a provider abstraction that a custom tree can implement. The runner-up is
`com.networknt:json-schema-validator`, which pulls in `jackson-databind`, `slf4j-api`, and `com.ethlo.time:itu`, so it is rejected for core
by reason (1). Both must pass the official JSON-Schema-Test-Suite for the keywords above (open question 1). **If no candidate
passes with a custom tree, the fallback is a validator written for the closed strict vocabulary, with fail-closed handling
for unknown keywords.**

**`pattern` (INV-05).** Java's `java.util.regex` is not ECMA-262 (`$` also matches before a final newline, and it has possessive
quantifiers, atomic groups, and inline flags). Core's `EcmaPattern` tokenizes a pattern, accepts only the ECMA-262 subset,
and rewrites it (`$` to `\z`, `^` unchanged, `\d`/`\w`/`\s` pinned to ASCII/ECMA sets, and `\p{…}` allowed with the Unicode
properties ECMA defines). Anything else is a `ConfigurationException` naming the schema path. The processor runs the same class.

### Dependency budget

**Required**

| Dependency | Why it is required | Alternative considered | Invariant it protects |
|---|---|---|---|
| A JSON Schema 2020-12 validator, leading candidate `dev.harrel:json-schema` (**1 jar**, runs over core's own tree; to be confirmed by a spike) | Local validation of every reply and every hand-built result, `$ref`, local-only keywords | `networknt` (needs Jackson 2 or 3, `slf4j`, `itu`: 4 jars and a Jackson-version coupling); a hand-written validator (larger security risk, drift) | INV-01, INV-05, INV-04 |

Everything else core needs is the JDK or in-house code, which is not a dependency but is listed so it is not hidden:

| In-house or JDK piece | Replaces | Notes |
|---|---|---|
| `java.net.http.HttpClient` | OkHttp, Apache HttpClient, a provider SDK | The OpenAI-compatible adapter's only transport (INV-02, INV-26). |
| `dev.squishling.json` (tree, parser, writer) | Jackson, Gson | Section 13 reasoning. |
| `EcmaPattern` | Joni, GraalJS | Checks and translates onto `java.util.regex`. |
| `System.Logger` | SLF4J API | Bridged by the user. |
| `ServiceLoader` | A DI or plugin library | Adapters, harnesses, the processor. |
| `java.util.concurrent`, virtual threads | Reactor, RxJava | |
| `java.security.MessageDigest` (SHA-256) | A hashing library | Experiment assignment and fingerprints. |

**Optional packages** (each a separate artifact, never pulled in by core)

| Artifact (illustrative) | Buys you | Third-party dependencies |
|---|---|---|
| `squishling-processor` | Generated units, build-time errors | **Build time only** (`annotationProcessorPaths`/`annotationProcessor`); none at runtime. Emits code with an internal writer, not JavaPoet. Depends on core for `EcmaPattern`, `WireNames`, `TypeRules`. |
| `squishling-spring-boot-starter` | Auto-config: `SquishlingRuntime` bean, `squishling.*` properties, unit beans from the processor index, `${…}` model aliases, an actuator endpoint, Micrometer token metrics | Spring Boot |
| `squishling-opentelemetry` | Spans and metrics per request. An observability package (an `OuterLoopAgent`), **not** an adapter. Optional and later. | OpenTelemetry API |
| `squishling-slf4j` | MDC and call id propagation | SLF4J |
| `squishling-jakarta-validation` | Map `@Size`/`@Min`/`@Max`/`@NotBlank`/`@Pattern` to the schema | Jakarta Validation API |
| `squishling-testing`, `squishling-junit5` | The scripted test adapter (F-TEST-01), assertions, JUnit extension | None / JUnit 5 |
| `squishling-coolhand` | The Coolhand outer-loop agent | The Coolhand client (TBD) |
| `squishling-bom` | Aligned versions | None |

**Artifact layout.** `squishling-core` holds the public API, annotations, engine, in-house JSON, validator seam, the
OpenAI-compatible adapter, and `System.Logger` use. Versions track the spec version, with a per-implementation patch level.
Publishing is to Maven Central with signing and reproducible builds. The runtime classpath of a deployed app contains
no processor and no compile-only annotation library.

**Supported adapters**

| Adapter | Where | Tier | Notes |
|---|---|---|---|
| **OpenAI-compatible** (F-ADAPT-07) | `squishling-core`, built and maintained with this implementation | Core, **initial scope** | The only provider adapter in the initial scope. `java.net.http` only, so it adds no dependency. It reaches OpenAI, Ollama, vLLM, LM Studio, Together, Groq, and gateways such as LiteLLM and OpenRouter. |
| **Scripted test adapter** (F-TEST-01) | `squishling-testing` | Core | A real `Adapter` (INV-25), not a provider adapter. |
| **Your own** (F-ADAPT-01, F-ADAPT-03) | Your code, registered through `Adapters.register` or `ServiceLoader` | Core | One method, `complete(Request)`. |
| **Spring AI, LangChain4j** (F-ADAPT-08) | Later, not in the initial scope | Extended | Candidates only, with no commitment. |

**Later (not in the initial scope).** Ecosystem adapters over Spring AI `ChatModel` and LangChain4j `ChatModel` are candidates, to be
built only on demand as separate optional artifacts that declare their library as `provided` (so `available()` is false, never a
crash, when it is absent). They are not planned for 1.0, no artifact name is reserved, and nothing in core depends on them.

**The OpenAI-compatible adapter.** `OpenAICompatibleAdapter.builder().baseUri(...).apiKey(Secret.of(...))` uses `java.net.http` only. It
refuses plain `http` to a non-loopback host unless `allowInsecureHttp(true)`, sends `Accept-Encoding: identity` and refuses a compressed reply, caps
the body (`maxResponseBytes`) while reading, and enforces `totalTimeout`. Each limit is a non-retried `LLMException` that names
the limit and never the URL or body. A failure status is classified by status before its body is read (INV-03).

**Native Image.** Record and enum reflection needs hints. The processor writes `reachability-metadata.json` for result types it can see.
Builder users supply their own.

**Positioning.** Squishling reaches providers through its **native OpenAI-compatible adapter**, which also reaches many providers through
gateways, so it needs no other client library. Ecosystem adapters over Spring AI or LangChain4j are possible later (see "Later" above), and
it would sit on top of those clients, not in competition with them. Its difference is the hardening workflow, escalation, and experiments.

### Tooling and style

Everything here is **development-only**: none of it is a runtime dependency, none of it appears in the Dependency budget's required
rows, and none of it ships in an artifact (P10, INV-26). It is the Java equivalent of the Ruby gem's `bundle exec rake` plus the exhale
gate. Style follows the ecosystem, not a house rule: **google-java-format in its AOSP profile**, which is the Google Java style with
**4-space indentation** (8 for continuations) and a 100-column limit. The 2-space Google profile is the same tool and was the
alternative. AOSP wins because 4 spaces is what the JDK, Spring, Jakarta, and JUnit sources use, so a contributor from the Spring side
(the likeliest adopters, who may later want the Spring AI adapter of F-ADAPT-08) finds nothing unfamiliar, and because annotation-heavy declarations (`@Squishling(...)` with nested
`@Step`s) stay readable one level deeper. Every Java block in this spec is written as that formatter leaves it.

| Concern | Choice: tools, strictness, thresholds | Why |
|---|---|---|
| Formatter | **Spotless** running **google-java-format** with `.aosp()`: 4-space indent, 8-space continuation, 100 columns, imports in one ASCII-sorted block with statics first, no wildcards, unused imports removed. CI runs `./gradlew spotlessCheck` and fails on a diff. Fix with `./gradlew spotlessApply`. `.editorconfig` mirrors it for editors, and Kotlin-DSL build files use `ktlint` through Spotless's `kotlinGradle` step. | One formatter with no options to argue about. Spotless gives a check mode and a pinned version through one Gradle task. |
| Linter and static analysis | **Error Prone** with every default warning promoted to an error (`javac -Werror`), plus `SuppressWarningsWithoutExplanation`, `WildcardImport`, and `MissingSummary` as errors. `-Xlint:all` on javac, `-Xdoclint:all` on `javadoc`. Generated sources are skipped (`disableWarningsInGeneratedCode`; the processor stamps `@Generated`). **No Checkstyle**: its Google ruleset overlaps google-java-format and its indentation rules disagree with the AOSP profile, so a second tool would contradict the first. | Error Prone finds real bugs at compile time and cannot disagree with the formatter. A suppression needs a comment (see the conventions below). |
| Type and nullability checking | **NullAway** (an Error Prone plugin) as an error with `OnlyNullMarked=true` and `CheckOptionalEmptiness=true`. Every package is `@NullMarked` (JSpecify) through `package-info.java`, and `@Nullable` is JSpecify's only. javac `--release 21`, with `-Xlint:all -Werror`. `org.jspecify:jspecify` is `compileOnly` (annotations only, ignored by the JVM when absent), so the Dependency budget is unchanged. JSpecify generics mode stays off until the build toolchain is JDK 22+. | Null is the failure mode a strict-schema library must not leak, and section 5 already needs a runtime-retained `Nullable`. JSpecify's is the one reflection can read. |
| Test framework | **JUnit 5** (Jupiter) with **AssertJ** (`assertThat`) and no mocking library. Tests install the scripted adapter (F-TEST-01) through `squishling-junit5`'s `@ExtendWith(SquishlingExtension.class)`: a fresh `ScriptedAdapter` per test, real provider calls forbidden, `Testing.reset()` afterwards. Unit tests make no network call. | This is the framework adopters use, and dogfooding the extension proves it. The scripted adapter is a real `Adapter`, so nothing else needs mocking. |
| Property or fuzz tests | **jqwik** (`@Property(tries = 1000)`, a JUnit Platform engine) in `check`. Targets: the JSON parser and writer round trip, the reply parser (fenced blocks, trailing text), `SchemaDeriver` (over generated records and sealed unions, the result is always strict: INV-01), `EcmaPattern` (accepted syntax, and agreement with the ECMA-262 fixtures: INV-05), wire-name conversion (idempotent, `@Wire` wins), and the normalizer's depth cap. **Jazzer** (`@FuzzTest`) runs the JSON parser and `EcmaPattern` in a nightly CI job, outside `check`. | The parser and the validator take model output, which is untrusted input. Generated inputs find what examples miss. |
| Conformance runner | `ConformanceSuite` is a JUnit 5 `@TestFactory` (tag `conformance`) that walks `conformance/**/*.json`, a git submodule pinned to the spec version. Each fixture is one `DynamicTest` named by its `id`: it builds the `Definition`, scripts a `ScriptedAdapter` from `script`, runs the call, and diffs `expect`, including the system prompt, the user-message JSON, and the strict schema. A second test fails if a Core ID has no fixture that `covers` it. Java-only cases live in `src/test/resources/conformance-local/`, and none may be skipped. | Wire parity with the reference is tested, not assumed (guide section 8). |
| Coverage | **JaCoCo** (0.8.14 or later, which reads Java 25 class files) through `jacocoTestCoverageVerification`: **90% line and 85% branch** overall, **95% line** for `dev.squishling.json`, `EcmaPattern`, `SchemaDeriver`, and `Payload`. Generated `*_Squished` and `*_Meta` classes are excluded. The floor lives in `build.gradle.kts`, and it is never lowered to get green. | Matches the Ruby gem's 90% line floor. The parsing and validating code carries the invariants, so it gets the stricter one. |
| Duplication and complexity | Duplication: **PMD CPD** through `de.aaschmid.cpd`, `minimumTokenCount = 100` (about 10 to 15 lines), main and test sources both, as `bin/exhale dry --include-tests` does. Complexity: **PMD 7** rules `CyclomaticComplexity` (method level 10), `CognitiveComplexity` (15), and `NPathComplexity` (200) as failures in `pmdMain`. | The Ruby CI's exhale gate, with a named tool and numbers. The whole codebase is swept, not only the diff. |
| Supply chain | Gradle **dependency locking** (`gradle.lockfile`, all configurations) and `gradle/verification-metadata.xml` (SHA-256 plus PGP). Audit: **OSV-Scanner** on the lockfile (`osv-scanner scan source --lockfile=gradle.lockfile`), in its own CI job on every PR and weekly, so `check` stays offline. Licenses: `com.github.jk1.dependency-license-report` `checkLicense` against an allow-list (Apache-2.0, MIT, BSD, EPL-2.0). Reproducible archives (`isReproducibleFileOrder`, no timestamps). The built artifacts are smoke-tested from a clean checkout (`smokeTest`: publish to a local repo, then a scratch consumer resolves them and calls `verify()`, once on the classpath and once on the module path). | OSV needs no API key and reads Gradle lockfiles. A locked, checksummed build means a dependency cannot change under the project, and a smoke test catches a broken `module-info` or a missing `ServiceLoader` entry. |
| CI matrix | GitHub Actions: **JDK 21** (the minimum) and **JDK 25** (the latest LTS) by **ubuntu**, **macos**, and **windows**, using Temurin. Separate jobs: `audit` (OSV, weekly and per PR), `fuzz` (Jazzer, nightly), and `live` (manual, with keys: `./gradlew liveExamples`, kept apart from CI like Ruby's `examples/`). `.gitattributes` pins LF line endings. | The two JDKs bound the supported range (section 8, ScopedValue). Windows catches path and line-ending mistakes in the file pipeline. |
| One command | **`./gradlew check`**: `spotlessCheck`, compile with Error Prone and NullAway, unit, property, and conformance tests, `jacocoTestCoverageVerification`, `pmdMain`, `cpdCheck`, `checkLicense`, `javadoc`, `docsSnippets`, and `smokeTest`. It needs no network and no key beyond a warm dependency cache. | The equivalent of `bundle exec rake`. Contributors run one thing, and CI runs the same thing. |

**Configuration sketch.** The key lines only. `.editorconfig`:

```ini
root = true

[*]
charset = utf-8
end_of_line = lf
insert_final_newline = true
trim_trailing_whitespace = true

[*.java]
indent_style = space
indent_size = 4
ij_continuation_indent_size = 8
max_line_length = 100

[*.kts]
indent_style = space
indent_size = 4

[*.{json,yml,yaml}]
indent_style = space
indent_size = 2
```

`build.gradle.kts` (formatted by `ktlint`; the module's plugins, repositories, and publishing are omitted):

```kotlin
java {
    toolchain.languageVersion = JavaLanguageVersion.of(21)
}

spotless {
    java {
        target("src/**/*.java")
        googleJavaFormat(libs.versions.googleJavaFormat.get()).aosp()
    }
}

tasks.withType<JavaCompile>().configureEach {
    options.release = 21
    options.compilerArgs.addAll(listOf("-Xlint:all", "-Werror"))
    options.errorprone {
        disableWarningsInGeneratedCode = true
        error("NullAway", "SuppressWarningsWithoutExplanation", "WildcardImport", "MissingSummary")
        option("NullAway:OnlyNullMarked", "true")
        option("NullAway:CheckOptionalEmptiness", "true")
    }
}

tasks.test {
    useJUnitPlatform()
}

tasks.jacocoTestCoverageVerification {
    violationRules {
        rule {
            limit {
                counter = "LINE"
                minimum = "0.90".toBigDecimal()
            }
            limit {
                counter = "BRANCH"
                minimum = "0.85".toBigDecimal()
            }
        }
    }
}

cpd {
    minimumTokenCount = 100
}

// The one command: `./gradlew check`.
tasks.check {
    dependsOn(
        tasks.jacocoTestCoverageVerification,
        tasks.javadoc,
        "checkLicense",
        "docsSnippets",
        "smokeTest",
    )
}
```

`package-info.java` in every package:

```java
@NullMarked
package dev.squishling.engine;

import org.jspecify.annotations.NullMarked;
```

**Style conventions** (the ones that follow from this spec's API)

- **Units and entry points.** A unit is an `UpperCamelCase` noun (`TicketTriager`, `InvoiceExtractor`), a policy base ends in `Policy`
  (`SupportPolicy`), and an entry point is a `lowerCamelCase` verb (`triage`, `extract`). A companion method is named for what it
  decides (`needsModel`, `routine`, `enterpriseNeverLow`), never `when`, `impl`, or `validate`. Generated types are
  `<Unit>_Squished` and `<Unit>_Meta`, the one underscore name, following Dagger's convention. They are `@Generated`, never edited by
  hand, and skipped by the formatter and Error Prone.
- **Wire names.** A Java identifier is never written in `snake_case` to mimic the wire: the codec derives `ticket_text` from `ticketText` and
  `in_progress` from `IN_PROGRESS` (P11). Write `@Wire("x")` only where the wire name must differ, and give it a test that pins the name
  against a fixture. Enum constants and `static final` fields are `UPPER_SNAKE_CASE`.
- **Nullability.** `@NullMarked` per package, JSpecify's `@Nullable` only (other `Nullable` annotations may be invisible to reflection, section 5).
  `Optional` appears in result records, where it is a wire shape, and nowhere in parameters or fields of engine code.
- **Test names.** A test method is a `lowerCamelCase` sentence about behavior with no `test` prefix (`routineTicketsNeverCallTheModel`,
  `escalatesPastARateLimit`). A property is named for the law it checks (`roundTripsEveryTree`). A conformance fixture `id` is dotted kebab
  case (`escalation.rate-limit-skips-step`) and is the test's display name. Assertions are AssertJ `assertThat` with static imports.
- **Suppressions are narrow and explained.** `@SuppressWarnings` goes on the smallest declaration or local variable, one check per annotation,
  with a comment on the line above that gives the reason and, where one applies, the invariant or issue (`// Safe: the codec checked it (INV-04).`). Error Prone enforces the comment (`SuppressWarningsWithoutExplanation`). PMD uses `// NOPMD: reason`, and CPD uses
  `// CPD-OFF: reason` with a closing `// CPD-ON`. A check is turned off for the whole build only in `build.gradle.kts`, with a comment, in
  a reviewed change.
- **Comments in code.** A comment sits on its own line above the code, never trailing and never aligned in a column, because the formatter
  does not keep alignment. This applies to the snippets in this spec too.
- **Never trade the gate for green.** Do not delete an assertion, mark a test `@Disabled`, lower a coverage or complexity threshold, or
  catch and swallow an exception to pass `check`. This is the same rule as the Ruby `AGENTS.md`.
- **Docs are tested.** Java snippets in the implementation's README and `docs/` are extracted and compiled against core in CI (`docsSnippets`, part of
  `check`). The snippets in this spec are illustrative and are not compiled.

## 14. Invariant conformance

| ID | How this design satisfies it |
|---|---|
| INV-01 | Types derive the schema. `SchemaDeriver` emits every component in `required` with `additionalProperties:false` at the root, nested records, `items`, `$defs`, union branches, and `$ref` targets. Free-form types are refused, and there is no `strict` switch. `SchemaStrictness` checks raw schemas. |
| INV-02 | Only `Adapter` implementations touch a provider. Core and the processor have no provider SDK or HTTP client. The built-in adapters register through `ServiceLoader`, the same path as custom ones. Adapters hold no mutable state. |
| INV-03 | `Adapter.httpFailure` and `contextLength` classify. The engine sees only `LLMException`, `RateLimitException`, `ConfigurationException`, and `RequestRejectedException`, and never reads a status or message. |
| INV-04 | The wrapper encodes the code's return and the fallback's return with the same codec and validates them against the same schema as an LLM reply. |
| INV-05 | The validator runs on every reply and every hand-built result. Conditional keywords are stripped from the request schema. `EcmaPattern` enforces ECMA-262 at schema build. |
| INV-06 | `Step` carries `attempts`. There is no retry count anywhere, and `overlay` replaces the escalation rather than merging. |
| INV-07 | The budget is checked in `LLMClient` before each request. The tally is lock-guarded, and an in-flight request is never cut short. |
| INV-08 | One `SquishlingException` base. User exceptions from code, validators, callbacks, and record constructors propagate unwrapped. |
| INV-09 | Output leaves only through `raw()`, `Squawk`, a `ReportSink`, and an apprentice's `report`. Exceptions and `Report` hide it from `toString`, and their fields are `transient` with non-`getX` accessors. |
| INV-10 | The apprentice shadow runs after the code path's result is fixed. Every shadow failure goes to the report's `error()`. The caller's `Squished` and exceptions are unaffected. |
| INV-11 | `Overrides` and `@Challenger` cannot express types, fields, validators, or the fallback. Assignment is a stateless SHA-256 bucket, and a failing challenger reverts. |
| INV-12 | `callId` and `"<callId>.<n>"` come from an `AtomicInteger`. Neither reaches the provider. |
| INV-13 | `Invoker` sends one stopped-call report, de-duplicated by exception identity. |
| INV-14 | `Payload.build` normalizes, sanitizes, then serializes on the caller's thread. Every refusal is one `InputRejectedException` with paths and no values. |
| INV-15 | `Image` and `Document` are non-record, non-serializable, with `transient` bytes and a redacted `toString`. Adapters alone read the bytes. |
| INV-16 | Only `@SquishContext` accessors, arguments, and `Overrides.context` are sent. Fields are never read. An unknown class is a `ConfigurationException` unless it implements `Squishable` or has a registered converter. |
| INV-17 | The default `Cache.SYSTEM` puts the cache point at the end of the system prompt, and `REQUEST` is opt-in. |
| INV-18 | `Params.RESERVED` is checked at the processor, at construction, and in `verify()`. `scope` never reaches a provider. |
| INV-19 | The generated subclass overrides only `@Squish` methods. The processor refuses `final` or clashing members, and F-DECL-12 is otherwise moot without open classes. |
| INV-20 | `verify()` reads processor metadata without initializing user types and calls no unit method, callback, or adapter `complete`. Its stated limit is the static initializers of result enums. |
| INV-21 | Routing state is internal and context-local. Shared maps are concurrent, and only provider requests run on worker virtual threads. Callbacks run on the caller's thread. |
| INV-22 | `OuterLoopAgent.around` sees `Call` and `Usage` only. Output reaches an agent only through the `ReportSink` capability interface. |
| INV-23 | `@SquishFallback` is the sole fallback. `@SquishRescue` is a handoff while the code runs. A harness returns only values its `Run` produced. |
| INV-24 | `ConfigurationException` and `InputRejectedException` are never retried, escalated, or sent to the fallback, and the type of the fallback's error is documented as the recoverable families only. `CancelledException` follows the same rule. |
| INV-25 | `squishling-testing` is optional and framework-free, and the fake is a real `Adapter`. Test errors extend `AssertionError`, not `SquishlingException`. |
| INV-26 | One required third-party library, a validator. No provider SDK or HTTP client library in core. Build-time and test tools are separate artifacts. |
| INV-27 | `Secret` is a non-serializable, redacted wrapper. Errors and logs carry classes and statuses, never provider text or keys. |

## 15. Deviations from Ruby, and open questions

**Deviations**

1. **Contract and code are separate members** (`@Squish` abstract, `@SquishImpl`). Ruby has one method. Reason: the contract never changes
   between stages, which keeps the diff additive and lets `Handoff` be a real parameter (P5, P6).
2. **`NotImplementedError` is not a routing signal** (F-ROUTE-02). The abstract state replaces it.
3. **`squish!` is a parameter**, not callable "anywhere beneath" a unit. A helper must be passed the `Handoff`.
4. **Sealed unions are typed and get an injected `type` discriminator** (F-SCHEMA-12). Ruby yields plain hashes. A Ruby author who writes the
   same `type` enum into each branch gets the same wire schema, which the shared schema fixtures check.
5. **Field `validate:` rules live on the unit** (F-VALID-02), because the record is shared and has no inputs.
6. **`CancelledException` is added** to the taxonomy as a leaf under the base.
7. **Callbacks and the builder differ in shape.** Annotated callbacks use the contract's own parameters, and builder callbacks take an `Inputs` value.
8. **`Squished<T>`** replaces `result.squished?` (P12).
9. **Date and UUID types** are accepted in results as an implementation convenience.
10. **`verify()` initializes result-type classes** (enums), a stated limit on INV-20.

**Open questions (with a recommendation)**

1. **Which JSON Schema validator?** Spike `dev.harrel:json-schema` over a custom tree, with a custom `pattern` evaluator, and run the JSON-Schema-Test-Suite for
   the keyword set. *Recommendation:* adopt it if it passes. Otherwise write a closed-vocabulary validator that refuses unknown keywords, rather
   than require Jackson.
2. **Literal additivity versus a flip.** Section 3's diff is additive because the code is a sibling. *Recommendation:* keep it, and do not add
   a "concrete `@Squish` method" shortcut. A second form would reintroduce a signature change.
3. **Union discriminator and wire parity.** *Resolved:* F-SCHEMA-12 is a reference-spec rule (property `type`, snake_case value), and
   non-object roots are wrapped per F-SCHEMA-13. Numbering is kept because other sections cite the later questions.
4. **Constructor exceptions on decode.** Propagating a record's compact-constructor exception, instead of treating it as invalid output, breaks retry.
   *Recommendation:* propagate (INV-08) and document `@SquishValidate` as the place for model-output rules.
5. **A `Result`-style API** (`Try<Squished<T>>`) in addition to exceptions. *Recommendation:* defer.
6. **Native Image.** Whether `reachability-metadata.json` generation covers the builder path. *Recommendation:* ship metadata for processor-visible types only at 1.0.
7. **`ScopedValue` on 25+.** Whether the multi-release JAR is worth the test matrix. *Recommendation:* ship the `ThreadLocal` holder only until `StructuredTaskScope` is final.
8. **`${…}` model aliases** in annotation values are an annotation-friendly stand-in for dynamic configuration. *Recommendation:* keep them in the starter first, and promote them to core if non-Spring users ask.
