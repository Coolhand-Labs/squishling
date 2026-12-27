# Squishling language specs

Design specs for bringing Squishling's DSL to other languages. These are **design documents, not code**: nothing here
changes the gem's code, and the Ruby behavior is unchanged.

| Document | What it is |
|---|---|
| [ruby-reference.md](ruby-reference.md) | The current Ruby DSL as a normative, language-neutral reference. It has 119 feature IDs (`F-*`), 27 invariants (`INV-*`), and the wire format. |
| [translation-guide.md](translation-guide.md) | The rules and procedure for turning the Ruby reference into a target-language spec. |
| [java.md](java.md) | Java 21+ |
| [csharp.md](csharp.md) | C# / .NET 8+ |
| [python.md](python.md) | Python 3.11+ |
| [typescript.md](typescript.md) | JavaScript / TypeScript (ESM, Node 20.19+, edge runtimes) |

**Read in this order:** the reference (skim sections 1-2 and 14), the guide, then the language you care about. Every
language spec has the same 15 sections, so they can be compared section by section.

Shared vocabulary: the **hardened path** (the code you wrote for a method, with no model call) and the **LLM path** are
defined once in [routing](../routing.md#hardening-a-path) and in the reference glossary (section 1). Specs for other
languages use the same terms.

## The one idea every implementation keeps

> One declaration owns the purpose, the schema, the routing, the policy, and the implementation. Adding or removing
> code never changes a caller, because both paths return the same validated, typed result.

## Tier legend

| Tier | Meaning |
|---|---|
| **Core** | Required for an implementation to call itself Squishling. |
| **Extended** | Specified now so Core doesn't foreclose it. Shipped later. |
| **Ruby-only** | Depends on a Ruby mechanism. The concept is mapped, and the mechanism isn't implemented. |

## The four implementations at a glance

| | Java | C# | Python | TypeScript |
|---|---|---|---|---|
| **Atomic unit** | `@Squishling` abstract class or interface. A processor generates the implementation. | `partial` class with bodyless `[Squish]` partial methods, completed by a source generator | `@squish(...)` on a typed function. A `Unit` class form shares policy. | `squish({...})` returns a typed async function. `.with()` / `.extend()` share policy. |
| **LLM-only means** | An abstract `@Squish` method | A bodyless partial method | A docstring-only (`...`) body | No `run` |
| **Hardened code is** | A separate `@SquishImpl` method | A separate `[SquishImpl]` method | The function body | `run` |
| **Handoff (`squish!`)** | Injected `Handoff<R>` parameter | Injected `Handoff<T>` parameter | Injected first parameter | Injected into `run`'s context |
| **Result type is** | Record / enum / sealed type | Record / enum / NRT | Pydantic model or dataclass (Pydantic optional) | Zod (or any Standard Schema) object |
| **`squished?` metadata** | `Squishling.detailed(...)` / `Squished<T>` | Generated `XDetailedAsync` returning `Squished<T>` | `fn.detailed(...)` | `fn.detailed(...)` |
| **Async model** | Blocking, on virtual threads | `Task` + `CancellationToken` | `async def` first, with a sync twin | Promise + `AbortSignal` |
| **Routing-state carrier** | `ThreadLocal` (`ScopedValue` later) | `AsyncLocal` | `contextvars` | `AsyncLocalStorage` (absent on some edge runtimes, with a stated degradation) |
| **Error base** | `SquishlingException` | `SquishlingException` (`SquishConfigurationException` avoids the `System.Configuration` clash) | `SquishlingError` | `SquishlingError` |
| **Build-time checks** | Annotation-processor errors | Roslyn analyzer diagnostics | `pyright` / `mypy` + `python -m squishling verify` | Types + a `verify` CLI |
| **Min runtime** | Java 21 | .NET 8 | Python 3.11 | Node 20.19, TS 5 |
| **Required runtime deps** | One JSON Schema validator (candidate `dev.harrel:json-schema`, pending a spike), plus an in-house JSON parser | **None** (an in-house validator for a closed keyword set) | `jsonschema` (Pydantic is an extra) | **None** (the Standard Schema interface is vendored as a type, and validation is the schema library's own) |
| **Formatter** | Spotless with google-java-format (AOSP, 4-space) | `dotnet format` with `.editorconfig` | Ruff (88 columns) | Prettier 3 (100 columns) |
| **Static analysis** | Error Prone with NullAway, warnings as errors | Roslyn analyzers `latest-all`, nullable on, warnings as errors | `ruff check`, `mypy --strict`, pyright strict | ESLint `strictTypeChecked`, `tsc` strict |
| **Tests** | JUnit 5, AssertJ, jqwik | xUnit v3, FsCheck | pytest, Hypothesis | vitest, fast-check |
| **One command** (the implementation's `rake`) | `./gradlew check` | `pwsh ./check.ps1` | `uv run nox` | `npm run check` |
| **HTTP** | `java.net.http` | `HttpClient` | stdlib `http.client` + `ssl` | global `fetch` |

In every implementation, **no provider SDK and no HTTP-client library is a required dependency** (INV-02, INV-26). Tooling is development-only and each implementation states it in a "Tooling and style" table (the rules are in [the guide](translation-guide.md#tooling-and-style-every-implementation-defines)).

## Adapters every implementation supports

An adapter is the only code that talks to a provider (INV-02). **The initial scope is one provider adapter: the native
OpenAI-compatible adapter**, built and maintained with each implementation, in its core package, on the platform's own HTTP
client (F-ADAPT-07). One declaration reaches OpenAI, Azure OpenAI, Ollama, vLLM, OpenRouter, LiteLLM, and any other server
that speaks the Chat Completions wire format, with no extra install. Ecosystem adapters (Spring AI, `Microsoft.Extensions.AI`,
LiteLLM, the Vercel AI SDK, and so on) are **later, optional packages** (F-ADAPT-08, Extended), and a scripted test adapter
lives in the test-support package.

| | Java | C# | Python | TypeScript |
|---|---|---|---|---|
| **OpenAI-compatible (in core)** | `java.net.http` | `HttpClient` | `http.client` + `ssl` | global `fetch` |
| **Ecosystem adapters** | Later (Spring AI, LangChain4j) | Later (`Microsoft.Extensions.AI`) | Later (LiteLLM) | Later (Vercel AI SDK) |
| **Scripted test adapter** | `squishling-testing` | `Squishling.Testing` | `squishling-pytest` | `@squishling/vitest`, `/jest` |

Ruby keeps its RubyLLM adapter and its own OpenAI-compatible one. Provider SDK adapters are never in core, and an implemented
adapter must keep the same classification line: it decides which error a provider failure is, and Squishling decides what
happens next (F-ADAPT-02, INV-03).

## Feature tier matrix

`C` = Core, `E` = Extended, `R` = Ruby-only, `C/E` = a Core part and an Extended part, `E/R` and `C/R` = an Extended or Core concept whose mechanism is Ruby-only (see that implementation's table). The four
implementations agree on the tier of all but 4 of the 119 features, and those 4 differ only in how a split is described.

| ID | Ruby | Java | C# | Python | TS |
|---|---|---|---|---|---|
| F-DECL-01 | C | C | C | C | C |
| F-DECL-02 | C | C | C | C | C |
| F-DECL-03 | C | C/E | C/E | C | C |
| F-DECL-04 | C | C | C | C | C |
| F-DECL-05 | C/E | C/E | C/E | C/E | C/E |
| F-DECL-06 | C | C | C | C | C |
| F-DECL-07 | C/E | C/E | C/E | C/E | C/E |
| F-DECL-08 | C | C | C | C | C |
| F-DECL-09 | E | E | E | E | E |
| F-DECL-10 | E/R | E | E | E | E/R |
| F-DECL-11 | C | C | C | C | C |
| F-DECL-12 | R | R | R | R | R |
| F-ROUTE-01 | C | C | C | C | C |
| F-ROUTE-02 | C | C | C | C | C |
| F-ROUTE-03 | C | C | C | C | C |
| F-ROUTE-04 | E | E | E | E | E |
| F-ROUTE-05 | C | C | C | C | C |
| F-ROUTE-06 | C | C | C | C | C |
| F-ROUTE-07 | C | C | C | C | C |
| F-ROUTE-08 | C | C | C | C | C |
| F-LAYER-01 | C | C | C | C | C |
| F-LAYER-02 | C | C | C | C | C |
| F-LAYER-03 | E | E | E | E | E |
| F-LAYER-04 | C/E | C/E | C/E | C/E | C/E |
| F-LAYER-05 | C | C | C | C | C |
| F-LAYER-06 | C | C | C | C | C |
| F-MODEL-01 | C | C | C | C | C |
| F-MODEL-02 | C | C | C | C | C |
| F-MODEL-03 | E | E | E | E | E |
| F-MODEL-04 | E | E | E | E | E |
| F-MODEL-05 | E | E | E | E | E |
| F-MODEL-06 | E | E | E | E | E |
| F-MODEL-07 | E | E | E | E | E |
| F-MODEL-08 | C | C | C | C | C |
| F-MODEL-09 | E | E | E | E | E |
| F-MODEL-10 | E | E | E | E | E |
| F-MODEL-11 | E | E | E | E | E |
| F-MODEL-12 | C | C | C | C | C |
| F-MODEL-13 | C | C | C | C | C |
| F-HARN-01 | C | C | C | C | C |
| F-HARN-02 | E | E | E | E | E |
| F-HARN-03 | E | E | E | E | E |
| F-HARN-04 | E | E | E | E | E |
| F-HARN-05 | E | E | E | E | E |
| F-HARN-06 | E | E | E | E | E |
| F-HARN-07 | E | E | E | E | E |
| F-HARN-08 | C | C | C | C | C |
| F-SCHEMA-01 | C | C/E | C | C | C |
| F-SCHEMA-02 | C | C | C | C | C |
| F-SCHEMA-03 | C | C | C | C | C |
| F-SCHEMA-04 | C | C | C | C | C |
| F-SCHEMA-05 | C/R | C/R | C | C | C/R |
| F-SCHEMA-06 | C | C | C | C | C |
| F-SCHEMA-07 | C | C | C | C | C |
| F-SCHEMA-08 | E | E | E | E | E |
| F-SCHEMA-09 | C | C | C | C | C |
| F-SCHEMA-10 | E | E | E | E | E |
| F-SCHEMA-11 | C | C | C | C | C |
| F-SCHEMA-12 | C | C | C | C | C |
| F-SCHEMA-13 | C | C | C | C | C |
| F-VALID-01 | C | C | C | C | C |
| F-VALID-02 | C | C | C | C | C |
| F-VALID-03 | C | C | C | C | C |
| F-VALID-04 | C | C | C | C | C |
| F-FAIL-01 | C | C | C | C | C |
| F-FAIL-02 | C | C | C | C | C |
| F-FAIL-03 | C | C | C | C | C |
| F-FAIL-04 | C | C | C | C | C |
| F-FAIL-05 | C | C | C | C | C |
| F-FAIL-06 | C | C | C | C | C |
| F-FAIL-07 | C | C | C | C | C |
| F-FAIL-08 | C | C | C | C | C |
| F-FAIL-09 | C | C | C | C | C |
| F-FAIL-10 | C | C | C | C | C |
| F-FAIL-11 | C | C | C | C | C |
| F-FAIL-12 | C | C | C | C | C |
| F-FAIL-13 | E | E | E | E | E |
| F-INPUT-01 | C | C | C | C | C |
| F-INPUT-02 | C/E | C/E | C/E | C/E | C/E |
| F-INPUT-03 | E | E | E | E | E |
| F-INPUT-04 | E | E | E | E | E |
| F-INPUT-05 | E | E | E | E | E |
| F-INPUT-06 | C | C | C | C | C |
| F-OBS-01 | C | C | C | C | C |
| F-OBS-02 | C | C | C | C | C |
| F-OBS-03 | C | C | C | C | C |
| F-OBS-04 | C/E | C/E | C/E | C/E | C/E |
| F-OBS-05 | E | E | E | E | E |
| F-OBS-06 | C | C | C | C | C |
| F-OBS-07 | C | C | C | C | C |
| F-APPR-01 | E | E | E | E | E |
| F-APPR-02 | E | E | E | E | E |
| F-APPR-03 | E | E | E | E | E |
| F-APPR-04 | E | E | E | E | E |
| F-EXP-01 | E | E | E | E | E |
| F-EXP-02 | E | E | E | E | E |
| F-EXP-03 | E | E | E | E | E |
| F-EXP-04 | E | E | E | E | E |
| F-EXP-05 | E | E | E | E | E |
| F-ADAPT-01 | C | C | C | C | C |
| F-ADAPT-02 | C | C | C | C | C |
| F-ADAPT-03 | C | C | C | C | C |
| F-ADAPT-04 | E | E | E | E | E |
| F-ADAPT-05 | E | E | E | E | E |
| F-ADAPT-06 | C | C | C | C | C |
| F-ADAPT-07 | C | C | C | C | C |
| F-ADAPT-08 | C | E | E | E | E |
| F-CONF-01 | C/E | C/E | C/E | C/E | C/E |
| F-CONF-02 | E | E | E | E | E |
| F-TEST-01 | C | C | C | C | C |
| F-TEST-02 | C | C | C | C | C |
| F-TEST-03 | C | C | C | C | C |
| F-TEST-04 | C | C | C | C | C |
| F-TEST-05 | C | C | C | C | C |
| F-TEST-06 | C | C | C | C | C |
| F-TEST-07 | E | E | E | E | E |
| F-VERIFY-01 | C | C | C | C | C |
| F-VERIFY-02 | C | C | C | C | C |
| F-CONC-01 | C/E | C/E | C/E | C/E | C/E |

## Cross-implementation decisions

The implementations were written independently against the same guide, and they converged on most things. **Decided** items are
settled and written into the reference or the guide. **Open** items are still a call to make.

### Decided

1. **Validation library.** Each implementation keeps its own choice (Java a vetted validator after a spike, Python `jsonschema`, C# an
   in-house validator, TypeScript the schema library's own), and the shared
   [conformance suite](translation-guide.md#8-conformance-how-four-implementations-stay-one-product) is the gate: a validator is
   acceptable only when it passes the same corpus (ECMA-262 `pattern`, `$ref`, integer coercion).
2. **Union schemas.** One rule for every implementation (F-SCHEMA-12): each object branch carries a required `type` property, a
   one-value string enum, with a distinct snake_case value. Java and C# add it in the codec, and Python and TypeScript
   authors declare it. Ruby is unchanged.
3. **Non-object roots.** The engine, never the adapter, wraps a non-object root as `{"value": ...}` and unwraps it after
   validation (F-SCHEMA-13), so adapters always receive an object root. Ruby is unchanged.
4. **Contract vs. code as one member or two.** Java and C# separate the contract from the hardened code so the
   Stage A to Stage B diff stays purely additive and the handoff is a real parameter. Python and TypeScript keep one
   function with an optional body. P6 says an additive diff is the test, not a single member.
5. **Experiment fingerprints.** The arm-assignment hash and the fingerprint digest are pinned (F-EXP-02), so one unit gets
   the same arm in every implementation. A fingerprint of a *callable* is its definition site, so it can't match across languages.
   That is expected for now, and a [GitHub issue](https://github.com/Coolhand-Labs/squishling/issues/253) tracks whether a
   callable needs an author-supplied name. No behavior changes.
6. **Adapters.** The only adapter in the initial scope is the native OpenAI-compatible one, built and maintained with each
   implementation, in its core. Ecosystem adapters are later, optional packages (F-ADAPT-08 is Extended outside Ruby).

### Open

7. **Wire naming.** The default is `snake_case` on the wire (P11), which surprises camelCase-only teams that read
   prompts. All four implementations keep the default and offer an explicit override, with a tool to print the mapping.
8. **Purpose from a docstring (Python).** It reads best, but the docstring is sent to the provider and is lost under
   `-OO`. The spec keeps `purpose=` as the explicit form and makes the docstring a convenience with a loud
   decoration-time error (Python Q3).
9. **Pattern safety (Python).** `re` has no timeout, and a bad developer-written pattern would run on model output
   (Python Q7).
10. **A per-unit configuration layer** (C# Q-8, for `IConfiguration`-style overrides without a redeploy) would add a
    layer the reference doesn't have. It is out of Core, and it should be a reference change first.
11. **Raw vs. parsed inputs in callbacks (TypeScript).** The reference says `squish_when`, the implementation, and
    `squish_fallback` get the input as it was passed. The TS implementation hands them the *schema-parsed* input when the input
    schema transforms or defaults values (TS deviation 2), so a predicate can see different values than a Ruby one
    would. **Recommendation:** accept it for typed ergonomics.
12. **`format` and sets.** The reference says standard `format`s are asserted locally and that result sets are refused.
    Python can only assert the formats `jsonschema` ships checkers for, and records that as a deviation.

The full lists of deviations and open questions are in section 15 of each language spec.

## Status

All documents are first drafts. The code snippets are illustrative, and none has been compiled: this machine has
only Java 8 and .NET 6, and no `tsc`. The Python snippets were syntax-checked with `py_compile`. Package names,
coordinates, and group IDs are placeholders.
