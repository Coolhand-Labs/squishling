# Squishling for JavaScript and TypeScript: implementation spec

The TypeScript implementation of the [Ruby reference](ruby-reference.md), written by the rules of the
[translation guide](translation-guide.md). It cites the reference's feature IDs (`F-*`) and invariants (`INV-*`).
Where it says nothing, the reference governs. This is a spec only: every snippet is **illustrative**, the package
names (`@squishling/core` and friends) are **TBD**, and no library code exists yet.

Targets: ESM, TypeScript 5+, Node 20.19+, Bun, Deno, and edge runtimes (Cloudflare Workers, Vercel Edge).

## 1. Design goals and idioms

| Goal (guide section 1) | What it means for TypeScript |
|---|---|
| Native | A function, not a class. Plain-object results, `async`/`await`, `AbortSignal`, `fetch`, `instanceof` errors, Standard Schema, ESM. No decorators, no `reflect-metadata`, no build step required. |
| One atomic unit | One `squish({...})` object literal owns purpose, schemas, routing, policy, and the optional implementation, and returns a typed async function. |
| Readable | The literal reads top to bottom: what it is, what goes in and out, which models, when the LLM is used, what happens on failure. Hovering the result shows inferred input and output types. |
| Ecosystem | Zod, Valibot, and ArkType through [Standard Schema](https://standardschema.dev); global `fetch`; vitest and jest; Express, Next.js, Hono; OpenTelemetry. All optional beyond the core, and none of them is a provider adapter. The one provider adapter in the initial scope is the built-in OpenAI-compatible one on global `fetch`. |
| Faithful | Every `INV-*` holds (section 14). Where TypeScript forces a different form, section 15 says so. |
| Lean | Zero required runtime dependencies. No provider SDK, no HTTP client, no schema library, no JSON Schema validator in core (section 13). |

Idioms used throughout:

- **Object arguments, no keyword introspection.** Ruby passes only the keywords a block declares. Every TS callback takes
  `(subject, ctx)`: the thing it judges first (input, result, error), an object of named extras second.
- **`undefined` means "not set". `null` means "unset an inherited value"** (F-LAYER-02) and is also JSON `null`.
- **camelCase in source, `snake_case` on the wire** (P11, section 5.4).
- **Types are inferred from schemas.** There is no second place to write a type, and no generic to pass by hand.
- **String-literal unions, not enums** (`"all" | "rejections"`), because they survive `as const`, JSON config, and bundlers.
- **Everything async returns a `Promise`.** There is no sync API: an adapter makes a network request.

## 2. The atomic unit

**Decision.** The unit is **`squish({ ... })`, which returns a typed async function** (the *unit*). The function carries
a few properties: `.detailed()`, `.bind()`, `.extend()`, `.definition`. It is the default entry point (F-DECL-04: calling
it is `call`). Several entry points (F-DECL-05) are several `squish()` declarations.

```ts
const triageTicket = squish({ name: "TicketTriager.call", purpose, input, output /* ... */ });
const r = await triageTicket({ ticketText });
// r: { priority: "low" | "medium" | "high"; team: string; note: string | null }
```

**Rationale (guide section 3 test: purpose, schema, LLM routing, failure behavior visible in one place).**

1. TS types erase, so the schema has to be a runtime value anyway. An object literal holding schemas next to
   `escalation`, `when`, `run`, `validate`, and `fallback` is the shortest place to see them all.
2. The result type is *inferred* from `output`, and the input type from `input`. The caller gets autocomplete and
   compile errors with no hand-written generics.
3. `run` is an ordinary property. Leaving it out is "no implementation" (F-ROUTE-02), and adding it is the hardening step
   (F-ROUTE-08). The diff is two added properties (section 3).
4. A class would force `this`, constructors, and decorators for no gain. TS developers read
   `defineConfig`/`createServer`-style literals, and the form tree-shakes and works in a single module.

**The Definition (guide section 4).** `squish()` lowers its literal to the language-neutral `Definition` (`unit.definition`,
frozen). The runtime sees only the Definition. The class sugar (below) and `createSquishling` lower to the same thing, so
there is one routing, validation, and escalation engine.

**Shared policy and inheritance (F-DECL-07, F-DECL-08, F-LAYER-06).** Two constructs, one for each level of the layering
stack (reference section 5):

```ts
import { createSquishling, squish } from "@squishling/core";
import { openaiCompatible } from "@squishling/core/openai-compatible";

// 1. Class-level settings = a layered `squish`. `.with()` returns a squish whose defaults are overlaid
//    by the F-LAYER rules (model/escalation replaced, params merged key by key, ...). Chains compose.
const support = squish.with({
  escalation: [{ model: "claude-haiku-4-5", attempts: 2 }, "claude-sonnet-5-5"],
  params: { temperature: 0 },
  budget: { output: 25_000 },
});
// null unsets an inherited key
const urgentSupport = support.with({ params: { temperature: null } });

// 2. Global config = an isolated runtime. The default runtime backs the top-level exports.
const rt = createSquishling({ adapter: openaiCompatible({ baseUrl, apiKey }), squawk });
const triage = rt.squish({
  // ... its own registries, config, and rotation counts
});
```

`unit.extend({ ...overrides })` derives a unit from a unit (the "subclass"). The child layers per F-LAYER, and its `run`
may call `ctx.super(input)`, which is one call and is never routed again (F-ROUTE-05).

**Optional class sugar (Extended).** For teams that think in classes, one mixin form lowers to the same Definition. Hooks are
protected methods with fixed names, discovered by name, never by reflecting over fields (INV-16):

```ts
class TicketTriager extends SquishUnit.of({
  name: "TicketTriager.call",
  purpose,
  input,
  context,
  output,
  escalation,
}) {
  readonly #tier: "free" | "enterprise";

  constructor(tier: "free" | "enterprise") {
    super();
    this.#tier = tier;
  }

  // squish_context
  protected context() {
    return { customerTier: this.#tier };
  }

  protected validate(r: Out) {
    return this.#tier === "enterprise" && r.priority === "low"
      ? "enterprise tickets are never low"
      : undefined;
  }
}

const r = await new TicketTriager("enterprise").call({ ticketText });
```

`extends` is inheritance (F-DECL-08), `super.run()` is one call, and a subclass `static layer = {...}` is overlaid by the same
rules. `SquishUnit.of` throws `ConfigurationError` if a subclass member would clobber `call`, `detailed`, `bind`,
`definition`, or a hook name (INV-19).

**Instance state for `squish_context` (F-DECL-06, F-INPUT-06).** Context is a *declared, typed channel*, never `this`
reflected:

1. **Declare** `context: <schema>`. Only its keys can leave the process (INV-16), and the parsed value is what is sent.
2. **Supply per call:** `triage(input, { context: { customerTier } })`. The call options type requires `context` when the
   schema has required keys.
3. **Bind once** for instance-like state: `const forAcme = triage.bind({ context: { customerTier: "enterprise" } })`
   returns a callable sharing the same compiled Definition (no schema rebuild). A factory closure is the idiomatic
   per-request or per-tenant form.
4. **Class sugar:** the `context()` method above.

Callbacks receive the same value as `ctx.context` (typed), which is how `validate` sees `customerTier`.

## 3. Canonical example

**Stage A: zero code.** No `run`, so every call goes to the LLM (illustrative):

```ts
import { squish } from "@squishling/core";
import { z } from "zod";

export const triageTicket = squish({
  name: "TicketTriager.call",
  purpose: "Assign a priority and a team to a support ticket.",
  input: z.object({ ticketText: z.string() }),
  context: z.object({ customerTier: z.string() }), // squish_context :customer_tier
  output: z.object({
    priority: z.enum(["low", "medium", "high"]),
    team: z.string(),
    note: z.string().nullable().describe("Anything unusual, or null."), // optional = nullable
  }),
  escalation: [{ model: "claude-haiku-4-5", attempts: 2 }, "claude-sonnet-5-5"],
  params: { temperature: 0 },
  budget: { output: 25_000 },
  validate: (r, { context }) =>
    context.customerTier === "enterprise" && r.priority === "low"
      ? "enterprise tickets are never low"
      : undefined,
  fallback: () => ({ priority: "medium", team: "support", note: null }),
});

const r = await triageTicket(
  { ticketText: "Checkout is down" },
  { context: { customerTier: "enterprise" } },
);
const { priority } = r; // "high", typed as "low" | "medium" | "high"
const d = await triageTicket.detailed(
  { ticketText: "Checkout is down" },
  { context: { customerTier: "enterprise" } },
);
const { squished } = d; // true (P12: metadata lives on the sibling entry point)
```

**Stage B: hardened.** The diff is two added properties. Nothing else changes, and callers do not change:

```diff
 export const triageTicket = squish({
   name: "TicketTriager.call",
   ...
+  when: ({ ticketText }) => !routinePattern.test(ticketText), // F-ROUTE-01: true means use the LLM
+  run: () => ({ priority: "low", team: "support", note: null }), // routine tickets, in code
 });
```

`run` returns a plain object, which is validated and typed exactly like a model reply (INV-04): returning
`{ priority: "urgent", ... }` is a compile error where the types can see it, and a runtime `InvalidOutputError` where they
cannot (a value from `JSON.parse`, an `any`).

**Handoff variant.** `run` gives up on what it cannot parse. `handoff` is injected, so the "only beneath a squished method"
rule (F-ROUTE-03) is enforced by scope:

```ts
export const readInvoice = squish({
  name: "InvoiceReader.call",
  purpose: "Extract the invoice number and total from a vendor document.",
  input: z.object({ vendor: z.string(), document: z.string() }),
  output: z.object({ invoiceNumber: z.string(), total: z.number() }),
  run: async ({ vendor, document }, { handoff }) => {
    try {
      const invoice = parserFor(vendor).parse(document);
      return { invoiceNumber: invoice.number, total: invoice.total };
    } catch (error) {
      if (!(error instanceof ParseError)) throw error; // the user's own errors are never wrapped (INV-08)
      return handoff({
        appendToPurpose: "The parser failed; the error is in the context.",
        context: { parseError: error },
      });
    }
  },
});
```

The declarative form (F-ROUTE-04) drops the `try/catch`:

```ts
export const readInvoice = squish({
  // ... name, purpose, input, and output as above
  rescue: [
    {
      on: ParseError,
      as: "parseError",
      appendToPurpose: "The parser failed; the error is in the context.",
    },
  ],
  run: ({ vendor, document }) => {
    const invoice = parserFor(vendor).parse(document);
    return { invoiceNumber: invoice.number, total: invoice.total };
  },
});
```

## 4. Feature mapping table

Every `F-*` ID from the reference (the `F-AREA-NN` scheme: area plus two digits). "Tier" is the tier in this implementation: Core and
Extended as in the reference, "Ruby-only" for the mechanism that is not implemented.

### 4.1 Declaration, routing, layering

| ID | TS form | Tier | Notes |
|---|---|---|---|
| F-DECL-01 | `squish({...})` returns a typed async function | Core | Section 2. |
| F-DECL-02 | `purpose: string \| (input, ctx) => string` | Core | The callable gets the parsed input and `ctx.context`. A JSDoc comment is never the purpose (tooling strips it). |
| F-DECL-03 | `output: StandardSchema`, or `fromJsonSchema(raw)` | Core | Section 5. Required for the LLM path (a unit with no `run` and no `output` fails `verify()`). |
| F-DECL-04 | The returned function is `call` | Core | `Klass.call(...)` = calling the function. |
| F-DECL-05 | One `squish()` per entry point; shared keys through `.with()` | Core (basic keys), Extended (rest) | All per-unit keys of section 7 are available on any declaration. |
| F-DECL-06 | `context: schema`, call option `{ context }`, `.bind()`, class-sugar `context()` | Core | Section 2. |
| F-DECL-07 | `squish.with({...})`, `createSquishling(config)`, `configure()` | Core (basic), Extended (rest) | Same keys as a unit, minus the ones that identify one (`name`, `purpose`, `input`, `output` stay optional defaults). |
| F-DECL-08 | `.with()` (settings), `.extend()` (a derived unit), class `extends` | Core | `ctx.super(input)` / `super.run()` is one call. |
| F-DECL-09 | `appendToPurpose: (string \| fn)[] \| false` | Extended | `false` drops inherited sections. Sections add down the chain: runtime, `.with`, unit, `handoff`. |
| F-DECL-10 | `appendToPurpose: [sourceOf(...)]` where the text is embedded at build time | Extended (concept), Ruby-only (Prism) | Mechanism: a bundler text import (`?raw`, `with { type: "text" }`) or a codegen step. No runtime `Function#toString` (minifiers rewrite it). Explicit text always works. |
| F-DECL-11 | `run` returns a plain object; no `result()` builder | Core | The builder only existed to reach a `Data` class. The return value is validated (INV-04). |
| F-DECL-12 | Not applicable to the function form | Ruby-only | There are no open classes. Class sugar checks name clashes at construction (INV-19). |
| F-ROUTE-01 | `when: (input, ctx) => boolean \| Promise<boolean>` | Core | True means the LLM. Decided before `run`. |
| F-ROUTE-02 | Omit `run`. `run: (_, { handoff }) => handoff()` is the explicit form | Core | No `NotImplementedError` route: "no body" is the absent property (guide section 5). |
| F-ROUTE-03 | `ctx.handoff(overrides?)` in `run` | Core | Section 6. Returns `Promise<Out>`. |
| F-ROUTE-04 | `rescue: [{ on: ErrorClass \| guard, as?, ...handoffOptions }]` | Extended | First match wins, `.extend()` child before parent. Refuses `SquishlingError` subclasses, test-support errors, non-`Error` classes. |
| F-ROUTE-05 | Context-local "in hook" frame (`AsyncLocalStorage`) | Core | Without ALS this guard is absent (section 8). |
| F-ROUTE-06 | `run`'s return goes through the same `accept()` as a model reply | Core | Plain object, `undefined`, string, anything. A mismatch is `InvalidOutputError`. |
| F-ROUTE-07 | `unit.detailed(...)` returns `Squished<T>` with `squished: boolean` | Core | P12. False for `run` and for a fallback. |
| F-ROUTE-08 | Add `when` and `run`; callers do not change | Core | Section 3. |
| F-LAYER-01 | `model` XOR `escalation`, a compile error and a runtime `ConfigurationError` | Core | Union type with `never` on the other key. |
| F-LAYER-02 | Params merge key by key; `null` unsets | Core | Reserved keys refused (INV-18). |
| F-LAYER-03 | `provider` is stored with the model of the same layer | Extended | `provider` without a model at that layer is a `ConfigurationError`. |
| F-LAYER-04 | One `overlay()` over the Definition | Core / Extended | Replace for model/escalation, harness, cache; limit by limit for budget; key by key for squawk and squawkOn; every sanitizer runs. |
| F-LAYER-05 | `handoff` options type omits `output`, `when`, `fallback`, `validate`, `sanitize` | Core | Compile-time and runtime refusal. |
| F-LAYER-06 | Inherited by `.with`, `.extend`, class `extends` | Core | `appendToPurpose` sections are added to. |

### 4.2 Models, harnesses, schemas, validation

| ID | TS form | Tier | Notes |
|---|---|---|---|
| F-MODEL-01 | `model: "m"` or `escalation: [...]` | Core | `escalation` decides attempts (INV-06). |
| F-MODEL-02 | `{ attempts }`, default 1 | Core | |
| F-MODEL-03 | `{ priority }` | Extended | `order` is not carried over: it is deprecated in Ruby, and a new implementation has no old callers. |
| F-MODEL-04 | `{ rotate }`, per-runtime `Map` keyed by label | Extended | Counted per label within one runtime and shared by every concurrent call. Not across processes or isolates. |
| F-MODEL-05 | `{ includeWhen: (input, ctx) => boolean }` | Extended | Applied before rotation. Empty result is `ConfigurationError`. |
| F-MODEL-06 | `{ provider }` | Extended | Meaning belongs to the adapter. |
| F-MODEL-07 | `{ adapter: "name" }` | Extended | Resolved once per call. An unknown name is `ConfigurationError` before the first request. |
| F-MODEL-08 | `{ params }` | Core | camelCase well-known keys, provider keys verbatim. |
| F-MODEL-09 | `{ cache }` | Extended | `"system" \| true \| false \| { scope, ...providerOptions }`. |
| F-MODEL-10 | `{ forwardRejected }` | Extended | Cap 4,000 characters. |
| F-MODEL-11 | `{ retryTemperature }` | Extended | |
| F-MODEL-12 | Engine behavior | Core | Same-step retries share a chat, a new step starts fresh. `repeated` and `RateLimitError` skip the rest of a step. |
| F-MODEL-13 | `configure({ defaultEscalation \| defaultModel })`, then the adapter's default | Core | Setting one clears the other. |
| F-HARN-01 | `harness: "escalation"` (default) | Core | |
| F-HARN-02 | `harness: "squishsum"` | Extended | Two samples via `Promise.all` over requests only (section 8). |
| F-HARN-03 | `harness: { type: "judgedSquishsum", judge, judgeInstructions }` | Extended | The judge sees the full input, uncapped, no opt-out (AGENTS.md). |
| F-HARN-04 | `judge: { type: "judgment", minConfidence }` | Extended (adapter-specific) | Needs `adapter.judgments`. Default 0.8. |
| F-HARN-05 | `compare: (a, b, ctx) => boolean` | Extended | Runs on the caller's context. |
| F-HARN-06 | `registerHarness(name, harness)` with `Harness<Options>` written against `Run` | Extended | Primitives: `receiver`, `inputs`, `label`, `steps`, `stages`, `stage`, `escalate`, `samples`, `judge`, `agree`, `log`. `receiver` is `undefined` in the function form (the class-sugar instance otherwise). |
| F-HARN-07 | The registry is a `Map` on the runtime | Extended | Built-in names cannot be replaced. |
| F-HARN-08 | Engine rule | Core | A harness returns only what its `Run` produced (a brand checked in `accepted()`). |
| F-SCHEMA-01 | Zod/Valibot/ArkType types: `string`, `number`, `int`, `boolean`, `array`, `object`, `tuple`, `enum`, and their constraints | Core | Section 5. |
| F-SCHEMA-02 | Strictness linter on the derived schema | Core | Refuses, never repairs, except closing objects that do not say (5.2). |
| F-SCHEMA-03 | `.nullable()` | Core | `.optional()`, `.default()`, `.catch()` are refused. |
| F-SCHEMA-04 | Plain, deep-frozen objects. Unions are native TS unions (object branches carry a `type` literal, F-SCHEMA-12) | Core | No result class: the value is a plain object, so `squished?` moved to `detailed()`. |
| F-SCHEMA-05 | Refuse `__proto__`, `constructor`, `prototype` as property names | Core (concept), list is Ruby-only | A plain object has no methods to shadow. These three are the prototype-pollution names. |
| F-SCHEMA-06 | `number` integral check, `Number.isSafeInteger` | Core | `3.0` and `1e3` parse to `3`. Integers past 2^53-1 are refused (precision is lost in `JSON.parse`). |
| F-SCHEMA-07 | `.describe()` or `.meta({ description })` | Core | Sent, never enforced. |
| F-SCHEMA-08 | Lib refinements (`.refine`, `.superRefine`) and, in `fromJsonSchema`, `if/then/else` and `dependent*` | Extended | Never sent (refinements are invisible to JSON Schema; the keywords are stripped as `LOCAL_ONLY_KEYWORDS`). |
| F-SCHEMA-09 | `new RegExp(pattern, "u")` at build time | Core | Native JS regex is ECMA-262. Invalid syntax is a `ConfigurationError` naming the path. |
| F-SCHEMA-10 | `fromJsonSchema<T>(schema)` in the optional `@squishling/json-schema` package | Extended | Local `$ref` only, remote refused, alias cycles refused. Its interpreter must assert the standard `format`s, as F-SCHEMA-01 requires. |
| F-SCHEMA-11 | See F-VALID-02 | Core | |
| F-SCHEMA-12 | Every branch of an object union declares `type: z.literal("<branch>")` (or a one-value enum); the linter checks presence, one-value-ness, and distinct values | Core | Authors declare it, so `z.infer` narrows on `type`. A branch with its own `type` member for another purpose is a `ConfigurationError` that says to rename it. |
| F-SCHEMA-13 | A non-object root (string, boolean, number, array, union) is wrapped by the engine as `{"value": …}` and unwrapped after validation | Core | The adapter always receives an object root. Error paths are relative to the declared schema (section 5.5). |
| F-VALID-01 | `validate: (result, ctx) => string \| string[] \| boolean \| void \| null \| Promise<...>` | Core | `undefined`, `null`, `true`, `""`, `[]` accept. `false` is a generic rejection. Not run on `run` or fallback returns. |
| F-VALID-02 | `fields: { priority: rule }` beside the schema | Core | Reshaped: a Zod field cannot hold a callable that sees `input`. `rule(fn, { description })` appends its description to the field's. Top-level fields only, runs after the schema and before `validate`. |
| F-VALID-03 | Validator messages carry `source: "validator"`, never `modelDerived` | Core | |
| F-VALID-04 | Exceptions from any callable propagate unwrapped | Core | |

### 4.3 Failures, inputs, observability

| ID | TS form | Tier | Notes |
|---|---|---|---|
| F-FAIL-01 | `SquishlingError` hierarchy (section 8) | Core | Test-support errors extend `Error` directly. |
| F-FAIL-02 | Adapter retries, then the next attempt in a fresh chat | Core | |
| F-FAIL-03 | `RateLimitError` skips the rest of its step | Core | Never sleeps. `retryAfter` is in seconds, or `undefined`. |
| F-FAIL-04 | `ConfigurationError` ends the call | Core | Never escalated, never given to `fallback`. |
| F-FAIL-05 | `RequestRejectedError { providerStatus, providerCode }` | Core | Overlong prompt is `LLMError`. |
| F-FAIL-06 | Parse, schema, and validator failures re-ask, then `InvalidOutputError` | Core | A fenced JSON reply is accepted. |
| F-FAIL-07 | `fallback: (error, ctx) => Candidate<Out>` | Core | Same validation as `run` (INV-04). `ctx` has no `handoff`. |
| F-FAIL-08 | `budget: { output, input }`, `false` lifts | Core | Checked before each request. Per-call `Run` tally. |
| F-FAIL-09 | Messages carry paths and positions only | Core | At most 20 listed. |
| F-FAIL-10 | `errorDetails[i].source: "schema" \| "validator" \| "parse" \| "squishling"` | Core | Library messages are flagged `modelDerived` (5.5). |
| F-FAIL-11 | `Error.cause`, sanitized by default | Core | `keepCause: true` is the opt-in to the original. |
| F-FAIL-12 | `finishReason`, `truncated` | Core | String union, open to provider values. |
| F-FAIL-13 | `DisagreementError { candidates, verdict, reason }` | Extended | |
| F-INPUT-01 | Plain JSON data, `Date`, `Set`, `Map` with string keys, errors, `Image`/`Document` | Core | Anything else is `ConfigurationError` unless it has `[toSquishling]()`. Depth over 100 is `InputRejectedError`. |
| F-INPUT-02 | `buildPayload`: normalize, sanitize, serialize, on the caller's context | Core (normalize, serialize), Extended (sanitize) | One `InputRejectedError`. |
| F-INPUT-03 | `sanitize: ({ value, path, reject }) => node`, one or an array | Extended | `path` is an array of names and indexes. Keys are never offered. |
| F-INPUT-04 | `Blob`, `File`, `Uint8Array`, `ArrayBuffer`, `ReadableStream`, `URL` | Extended | Section 9. |
| F-INPUT-05 | `maxFiles` 20, `maxFileBytes` 20 MB, `maxTotalFileBytes` 100 MB | Extended | |
| F-INPUT-06 | Only the declared `context` schema's parsed keys | Core | |
| F-OBS-01 | `squawk: ({ output, metadata, error }) => void \| Promise<void>` | Core | Gets the whole object. Awaited inline. Exceptions propagate. |
| F-OBS-02 | `squawkOn: "all" \| "rejections" \| "retries" \| "final" \| list` | Core | |
| F-OBS-03 | One final stopped-call report | Core | |
| F-OBS-04 | `crypto.randomUUID()`; `{ callId }` call option; `callId:` declaration; `withCallId()` | Core (generated), Extended (supplied) | `withCallId` needs ALS. |
| F-OBS-05 | `outerLoopAgent: { around(call, next), report?, ... }` | Extended | Section 10. |
| F-OBS-06 | `logger: { debug, warn, error }`, default silent | Core | Never the response. |
| F-OBS-07 | `Usage { inputTokens, outputTokens, cacheReadTokens?, cacheWriteTokens?, thinkingTokens? }` | Core | |

### 4.4 Apprentice, experiments, adapters, config, testing, verification

| ID | TS form | Tier | Notes |
|---|---|---|---|
| F-APPR-01 | `apprentice: true \| false \| { when, compare, key, report, reportBaselineOutput, goal, runner }` | Extended | |
| F-APPR-02 | `key` yields `"same" \| "bothEmpty" \| "baselineOnly" \| "apprenticeOnly" \| "different" \| "apprenticeError"` | Extended | |
| F-APPR-03 | `runner: "inline" \| "background" \| (job) => void`; `apprentice.drain()` | Extended | Non-inline copies inputs and the result with `structuredClone`. On serverless pass `(job) => waitUntil(job())`. |
| F-APPR-04 | `recordOutcome({ chosen, requestId \| callId, apprentice, person })` | Extended | |
| F-EXP-01 | `experiment: { name, goal, hypothesis, window, splitBy, challenger }` | Extended | Exclusive with `apprentice` (checked by `verify()`). |
| F-EXP-02 | Async digest (`crypto.subtle`) of key + unit into 10,000 buckets | Extended | Must match reference F-EXP-02 (SHA-256 of `"<key>\n<unit>"`, first 4 bytes big-endian, mod 10000). Callable fingerprints: open question 5. |
| F-EXP-03 | `challenger: { trafficPercent, ...handoffOptions, squish, implementation, revertOn, arguments, outputSchemaOverride }` | Extended | The key set excludes `fields`, `validate`, `fallback`, `when`, `squawk`, `callId`, `sanitize`. |
| F-EXP-04 | Revert on `InvalidOutputError`, `LLMError`, `revertOn` classes, a refused transformed input | Extended | |
| F-EXP-05 | `window`, `experimentEnded`, `experimentRunning`, `configure({ experimentsEnabled })` | Extended | |
| F-ADAPT-01 | `interface Adapter { name; complete(request, { signal }); available?; judgments?; judge?; images?; mediaTypes? }` | Core | `captureContext`/`withContext` are dropped: they bridge Ruby worker threads and `AsyncLocalStorage` already flows across `await`. |
| F-ADAPT-02 | `httpFailure(status, { retryAfter })` helper in `@squishling/core/adapter` | Core | Same status mapping as the reference. `contextLength?(failure)` hook. |
| F-ADAPT-03 | `registerAdapter(name, factory)` on the runtime | Core | One registry for built-in and custom adapters. |
| F-ADAPT-04 | `adapter: [candidateA, candidateB]` | Extended | First registered, installed, `available()`. None usable is `ConfigurationError` naming the skipped ones. |
| F-ADAPT-05 | `SQUISHLING_ADAPTER`, read from `runtime.env` (default `process.env` if present) at resolution | Extended | On Workers pass `env` to `createSquishling`. |
| F-ADAPT-06 | `Secret` class | Core | 5.5 and section 13. |
| F-ADAPT-07 | `openaiCompatible({...})` on global `fetch`, in `@squishling/core/openai-compatible` | Core | The only provider adapter in the initial scope, built and maintained with the implementation, in the core package. Section 13. |
| F-ADAPT-08 | Ecosystem adapter: a Vercel AI SDK `LanguageModel` wrapper (`@squishling/ai-sdk`) is a candidate | Extended | Later, on demand, no commitment. Not in the initial scope, and not planned for the first release. Section 13. |
| F-CONF-01 | `configure({...})`, `getConfig()`, `resetConfig()`; `createSquishling(config)` for isolation | Core (basic), Extended (rest) | `configure` merges, a call reads one frozen snapshot at start. |
| F-CONF-02 | `apprenticeEnabled`, `experimentsEnabled` | Extended | |
| F-TEST-01 | `fakeAdapter()` in `@squishling/core/testing`, a real `Adapter` | Core | Section 11. |
| F-TEST-02 | `fail("rateLimit", { retryAfter })` and the other intents | Core | |
| F-TEST-03 | `fake.requests`, `.conversations`, `.requestsFor({...})` | Core | |
| F-TEST-04 | `assertNoLlmCall`, `assertLlmCalls`, `forbidProviderCalls()` | Core | Throw `TestSupportError`, never `SquishlingError`. |
| F-TEST-05 | `stubResult(unit, value)`, `stubError(unit, ErrorClass)` | Core | The result is built through the unit's schema. |
| F-TEST-06 | `validateReply`, `fallbackFor`, `preview`, `validReplyFor`, `invalidReplyFor` | Core | |
| F-TEST-07 | `withApprentice`, `captureApprentice`, `withChallenger`, `withChampion` | Extended | |
| F-VERIFY-01 | `verify(): Report` and `verify.assert()` | Core | Section 12. |
| F-VERIFY-02 | `squishling verify <entries>` CLI, `toBeSquishlingValid` matcher | Core (the concept) | |
| F-CONC-01 | Context-local routing state; only adapter requests overlap | Core (the rule), Extended (samples) | Section 8. |

## 5. Schema and typed results

### 5.1 Standard Schema in, JSON Schema derived

`input`, `context`, and `output` accept **any [Standard Schema v1](https://standardschema.dev) value** (Zod 3.24+, Zod 4,
Valibot, ArkType, and others). Core knows only the `~standard` interface (a ~60-line type, vendored, no runtime import):
`validate(value)` returns `{ value } | { issues }`, and `types.input`/`types.output` drive inference.

Standard Schema does not say how to get JSON Schema, and the provider needs one. Core resolves it in this order:

1. `output: withJsonSchema(schema, json)`: an explicit pair, for any library or a hand-tuned schema.
2. The schema's own Standard JSON Schema extension, when the library exposes one (checked by feature, not by vendor).
3. A converter registered with the runtime: `configure({ converter: zod })`, where `zod` comes from
   `@squishling/core/zod` (which calls Zod 4's built-in `z.toJSONSchema`, an optional peer), `/valibot`
   (`@valibot/to-json-schema`), or `/arktype` (`type.toJsonSchema()`).
4. Otherwise a `ConfigurationError` that names the vendor and the fix.

Derivation is lazy (first call or `verify()`), so import order does not matter. It runs against the **input side**
(`io: "input"`): the model's reply is what the schema *accepts*, and the value the caller gets is what it *produces*.
This is why `.transform()` and `z.coerce` are legal and typed correctly, while `.default()` is refused.

### 5.2 Strictness (INV-01, F-SCHEMA-02, F-SCHEMA-03)

A small in-house **strictness linter** (about 150 lines, no dependencies) walks the derived schema as it will be sent. It is
independent of the library, so it also protects `fromJsonSchema` and `withJsonSchema` input. It checks the root,
`properties`, `items`, `prefixItems`, `$defs`/`definitions`, `anyOf`/`oneOf`/`allOf` branches, and every `$ref` target:

| Case | Behavior |
|---|---|
| Object with `properties` and no `additionalProperties` (a library's non-strict default) | **Closed** (`additionalProperties: false` is added), for a *library-derived* schema only. Meaning-preserving, and what the Ruby DSL does. A raw JSON Schema given to `fromJsonSchema` / `withJsonSchema` is never repaired: it must already say it, or it is a `ConfigurationError` naming JSON paths (F-SCHEMA-02, F-SCHEMA-10). |
| `additionalProperties: true` or a schema (`z.looseObject`, `.catchall`) | **Refused** unless the object has no `properties` (a free-form map, which is not covered). |
| A key missing from `required` (`.optional()`, `.default()`, `.catch()`, `z.exactOptional`) | **Refused.** The error says "use `.nullable()`". A key cannot be repaired into a nullable. |
| `.nullable()` (`anyOf: [X, { type: "null" }]` or `type: [X, "null"]`) | The wire form is normalized to `anyOf`, like the reference's `optional`. |
| `z.enum`, `z.literal` | `enum` / `const`. Enum values are data and are never case-converted. |
| `z.discriminatedUnion`, `z.union` | `anyOf` (a converter's `oneOf` is normalized to it). Each branch is linted as an object, and (F-SCHEMA-12) each declares `type: z.literal("<branch>")` with distinct values; a union of strict objects with that property is fine. |
| Recursion (`z.lazy`, getter recursion) | `$ref` to `$defs`. Recursion through `properties`/`items` is fine. Remote `$ref` is refused and never fetched. A self-referential alias is refused. |
| `z.set` / `z.map`, or any `uniqueItems` | **Refused** in a result (use an array or a list of records), matching F-SCHEMA-01. Accepted as an *input* and sent as an array. |
| Descriptions and constraints (`describe`, `min`, `max`, `regex`, `length`, `int`) | Sent as the converter emits them. Never enforced by the provider's promise alone (5.3). |
| A `strict: false` option | Does not exist. Squishling has no flag to turn strictness off. |
| Prototype-pollution names (F-SCHEMA-05) | Refused as property names. |

All refusals are one `ConfigurationError` listing JSON paths, never values.

**Compile-time help.** `output` is typed `StrictOutput<O>`: a type that resolves to a readable error string if
`Out<O>` has an optional key (`{} extends Pick<T, K>`). The mistake shows in the editor before `verify()` runs.

### 5.3 Local validation (INV-05)

Every reply, `run` return, and fallback return goes through one function, `accept(candidate)`, with three layers:

1. **Parse.** `JSON.parse`, tolerating a code fence (F-FAIL-06).
2. **Structural guard** (in-house, about 150 lines, closed world). It checks the reply against the strict schema that was
   sent: `type` of containers and scalars, `required`, `additionalProperties: false` (so a library that *strips* unknown
   keys cannot hide an extra key), `enum`/`const`, `items`/`prefixItems`, `anyOf`, and local `$ref`. It is the
   library-independent floor for INV-01 and INV-05, and runs on the wire form of the value.
3. **The library's `validate`.** It enforces the rest: constraints, formats, refinements (the local-only conditionals of
   F-SCHEMA-08), transforms, and the typed output. Every keyword the converter put in the sent schema is enforced by the
   library it came from.

`pattern` is JavaScript `RegExp`, which is ECMA-262: `^` and `$` anchor the whole string (no `m` flag), unlike Ruby's
default. Core compiles every `pattern` and `patternProperties` key with `new RegExp(p, "u")` when the schema is derived.
A pattern that fails is a `ConfigurationError` naming the path. A library regex carrying flags `i`, `m`, `s`, or `y` is
refused by the bridge, because JSON Schema `pattern` cannot carry them and the sent and enforced meanings would differ.

Integers (F-SCHEMA-06): `JSON.parse` already maps `3.0` and `1e3` to `3`. An `integer` that is not a safe integer is
refused, because `JSON.parse` has lost precision before Squishling sees it.

### 5.4 Wire names (P11)

TS source is camelCase. The wire (reference section 15) uses the declared name, **default `snake_case`**.

- **Policy:** `naming: "snakeCase"` (default) or `"asDeclared"` (per runtime, `.with`, or unit). `asDeclared` suits teams
  that write `snake_case` keys in their schemas.
- **Algorithm:** lower-case with `_` inserted at `lower|digit -> Upper` and `Upper Upper -> lower` boundaries
  (`ticketText` -> `ticket_text`, `ticketID` -> `ticket_id`, `line1Text` -> `line1_text`).
- **Override:** `.meta({ "x-squishling-wire": "ticket_txt" })` on the property's schema (a `fromJsonSchema` schema just
  uses its own names). The `x-squishling-*` keywords are stripped before sending.
- **Where it applies:** every declared property of `output` at every depth (the schema is rewritten to wire names, with a
  wire-to-TS map built once per unit, so a name need not round-trip); the **top-level** keys of `input` and `context`
  (the argument names; nested input keys are data and pass through unchanged); enum values and free-form map keys never.
- **Direction:** the model's reply is renamed to TS names *before* the library validates it, and `run`/`fallback` values
  are checked in TS names. Re-ask messages and `errorDetails` paths use wire names, which are what the model saw.
- **Refusals:** two names that collide on the wire are a `ConfigurationError`. Renaming uses `Object.defineProperty` /
  `Object.fromEntries`, never `obj[key] =`, so a model-chosen `__proto__` key cannot pollute.

### 5.5 Results and metadata (P12, F-SCHEMA-04, F-ROUTE-07, F-FAIL-10)

The result is a **plain, deep-frozen object**. A union with several non-null branches is just a TS union, narrowed on its `type`
property (F-SCHEMA-12). A non-object root is a bare value to the caller, but on the wire the engine wraps it as
`{"type":"object","properties":{"value":<schema>},"required":["value"],"additionalProperties":false}` and unwraps it after validation
(F-SCHEMA-13), so adapters always get an object root, and error paths are reported against the declared schema.

```ts
interface Squished<T> {
  value: T;
  squished: boolean; // false for run and fallback returns
  callId: string;
  requestId: string | null; // the accepted request, e.g. "<callId>.2"
  model: string | null;
  attempts: number;
  usage: Usage | null;
  fallback: boolean;
}

// identical routing to triageTicket(input)
const d: Squished<Out> = await triageTicket.detailed(input);
```

Messages from the library's schema issues may echo the model's value (some libraries do). They are therefore **never put in
`error.message` or logs**. They appear only in `errorDetails` (tagged `source: "schema"`, `modelDerived: true`) and in the
re-ask sent to the same provider. Validator messages (`validate`, `fields`) are the developer's, tagged `source: "validator"`.
Prefer `fields`/`validate` over `.refine` for messages meant for the model.

## 6. Routing and handoff

```text
call -> parse input with the input schema                      [the caller's own typed input; see deviation 2]
     -> when(input, ctx)?  yes -> LLM path
     -> run absent?        yes -> LLM path
     -> run(input, ctx)    -> accept()                         [returns Out; may call ctx.handoff()]
     -> rescue / handoff   -> LLM path with per-call overrides
LLM path -> build payload (normalize, sanitize, serialize)     [caller's context, INV-14, F-INPUT-03; only this path
                                                                 can raise InputRejectedError]
         -> harness -> escalation steps -> adapter.complete -> accept() -> validate -> result
          failure -> fallback(error, ctx) -> accept()
```

- **Input parsing** is the first step, on every path. A parse failure is the caller's error: it throws `InputRejectedError`
  carrying the schema issues' paths and never a value (INV-14, INV-09). It happens before any routing, so it is never
  retried, escalated, sent to `fallback`, rescued, or reverted by a challenger (INV-24), and `squawk` does not hear of it.
- **`when(input, ctx)`** runs before `run`, on the parsed input. `ctx` is `{ context, signal, callId }`. A truthy return
  uses the LLM. An exception propagates (INV-08).
- **`run(input, ctx)`** is the implementation (the hardened path). `ctx` adds `handoff`, `super` (only in `.extend()` units), and
  `signal`. Its return, a promise included, is passed to `accept()`.
- **`handoff(overrides?)`** is a closure created for this call. It returns `Promise<Out>` and takes the per-call overrides
  (F-LAYER-05): `purpose`, `appendToPurpose`, `context`, `model`/`escalation`, `provider`, `params`, `cache`, `harness`,
  `budget`. It cannot take `output`, `when`, `fallback`, `validate`, `sanitize` (a type error and a runtime refusal).
  Rules, all by scope: it is absent from `when`, `validate`, and `fallback` contexts (a type error); a call to it after
  `run` settled throws `ConfigurationError`; passing it to a helper works (F-ROUTE-03: "anywhere beneath"). It may be called
  more than once. Request numbering and the budget continue across calls.
- **`rescue`** (Extended) wraps `run`: when `run` throws an error matching an entry (`instanceof`, or a guard
  `(e) => e is T`), the call is handed off with `{ [as ?? "error"]: { name, message } }` as context (class name and
  message only, like any error in context). It never rescues `SquishlingError`, `NotImplementedError`-style sentinels, or
  `TestSupportError`, and never rescues an error from `when`, the LLM path, or `fallback`. First match wins.
- **Inner calls (F-ROUTE-05).** A frame marks "running inside this unit's own hook" (`when`, `fallback`, a purpose
  callable). A call to the same unit inside it skips routing and runs `run`. A recursive call from `run` is a new call.

## 7. Escalation, harness, params and cache

```ts
// autocomplete without closing the set
type ModelName = KnownModel | (string & {});

interface Step {
  model: ModelName;
  attempts?: number | undefined; // default 1
  priority?: number | undefined;
  rotate?: boolean | undefined;
  includeWhen?: ((input: In, ctx: StepContext) => boolean) | undefined;
  provider?: string | undefined;
  adapter?: string | undefined;
  params?: Params | undefined;
  cache?: Cache | undefined;
  forwardRejected?: boolean | undefined;
  retryTemperature?: number | undefined;
}

// `readonly` so `as const` arrays are accepted
type Escalation = readonly (ModelName | Step)[];

// F-LAYER-01 as a type: one of the two, never both
type ModelChoice =
  { model: ModelName; escalation?: never } | { escalation: Escalation; model?: never };

interface JudgedSquishsum {
  type: "judgedSquishsum";
  compare?: Compare | undefined;
  judge?: (Step & { type?: "chat" | "judgment"; minConfidence?: number }) | undefined;
  judgeInstructions?: string | undefined;
}

// a string is a registered name, an object is a custom harness with its own options
type Harness =
  | "escalation"
  | "squishsum"
  | "judgedSquishsum"
  | JudgedSquishsum
  | { type: string; [option: string]: unknown };

type Cache =
  "system" | boolean | { scope?: "system" | "request"; [providerOption: string]: unknown };

interface Params {
  temperature?: number | undefined;
  maxOutputTokens?: number | undefined;
  thinking?: unknown;
  [providerKey: string]: unknown;
}
```

```ts
const escalation = [
  { model: "claude-haiku-4-5", attempts: 2 },
  "claude-sonnet-5-5",
] as const satisfies Escalation;
```

- **Attempts come only from the escalation** (INV-06). There is no `retries` option. `model: "m"` is one attempt.
- A bare model string is shorthand for `{ model, attempts: 1 }`. Steps tied on `priority` form a tier that rotates; give every
  step a `priority` or none.
- **Params.** Well-known keys are camelCase (`maxOutputTokens`) and canonical in the Definition (`max_output_tokens`).
  Provider-specific keys pass through verbatim, as the provider names them. Reserved keys (`model`, `messages`,
  `tools`, `stream`, `responseFormat`/`response_format`, `cacheControl`/`cache_control`, and the structured-output
  format keys) are refused in either casing (INV-18).
- **Cache.** The default is `"system"` (INV-17). Only an adapter that supports caching acts on it. `scope` is Squishling's
  key and never reaches a provider.
- **Harness options** are validated when the unit is declared, before any request. A custom harness has the typed shape
  `Harness<Options>` with `validateOptions(options)` and `call(run, options)`.
- **Budget** (`budget: { output?: number | false; input?: number | false }`) lifts per limit with `false`. The input total
  counts cache writes, and counts cache reads only with `budgetCountsCacheReads`.

## 8. Errors and async/cancellation

```ts
declare class SquishlingError extends Error {
  readonly code: string; // "SQUISHLING_..."
  static is(e: unknown): e is SquishlingError;
}

// never retried, escalated, or given to fallback
declare class ConfigurationError extends SquishlingError {}

declare class RequestRejectedError extends ConfigurationError {
  providerStatus?: number;
  providerCode?: string;
}

declare class VerificationError extends ConfigurationError {
  report: Report;
  problems: readonly Problem[];
}

// Adapter::MissingGemError: a peer failed to import
declare class MissingDependencyError extends ConfigurationError {}

declare class InputRejectedError extends SquishlingError {
  rejections: readonly { path: string; message: string }[];
}

declare class InvalidOutputError extends SquishlingError {
  errors: readonly string[];
  errorDetails: readonly ErrorDetail[];
  attempts: number;
  models: readonly string[];
  finishReason?: string;
  readonly truncated: boolean;
  // a getter on the prototype: not enumerable, not in JSON
  get raw(): string | undefined;
}

declare class DisagreementError extends InvalidOutputError {
  candidates: readonly unknown[];
  verdict?: string;
  reason?: string;
}

declare class BudgetExhaustedError extends InvalidOutputError {
  limit: "input" | "output";
  max: number;
  used: number;
}

declare class LLMError extends SquishlingError {}

declare class RateLimitError extends LLMError {
  retryAfter?: number; // seconds
}
```

- **`instanceof` plus `code`.** `instanceof` is the primary check. Because two copies of the package (duplicate installs, a
  bundler split) break `instanceof`, every error also has a stable string `code` and `SquishlingError.is()`, which tests a
  `Symbol.for("squishling.error")` brand.
- **`cause`** is the standard ES2022 `Error.cause`. Only adapters set it, and as a sanitized stand-in (class, status, stack) by
  default (F-FAIL-11, INV-27).
- **No serializer leaks.** `raw`, provider bodies, and credentials are never own enumerable properties, so
  `JSON.stringify`, `structuredClone`, `util.inspect`, and error trackers do not carry them.
- **Exceptions by default.** There is no `Result`-style API in this release (open question 7).
- **User exceptions** from `run`, `when`, `validate`, `fields`, `fallback`, `compare`, `sanitize`, and `squawk` propagate as
  they are thrown (INV-08).
- **Promise-only.** A unit is `async`. Everything it does before the first request (parse, `when`, `run`, and on the LLM path the payload) is inside the
  returned promise, so it never throws synchronously.
- **Cancellation.** Every call takes `{ signal?: AbortSignal }`, and `{ timeout: ms }` is sugar for
  `AbortSignal.timeout(ms)` combined with `AbortSignal.any`. The signal reaches `when`/`run`/`validate` (as `ctx.signal`) and
  every `adapter.complete(request, { signal })`. On abort the call rejects with `signal.reason`, **unwrapped** (an
  `AbortError` is neither an `LLMError` nor an `InvalidOutputError`), and `fallback` is **not** run: the caller cancelled,
  they did not fail. State stays consistent: rotation counts are advanced once, synchronously, at call start; token tallies
  hold only responses that arrived; per-call state is discarded.
- **Routing state: `AsyncLocalStorage`.** Used for the in-hook frame (F-ROUTE-05), `withCallId` (F-OBS-04), and `Testing`
  scopes. It is wired by the package's `imports` map: Node, Bun, and Deno get `node:async_hooks`. Cloudflare Workers and the
  browser get a stub, because `node:async_hooks` is available only behind a flag there. You can supply one on any runtime:
  `createSquishling({ asyncContext: new AsyncLocalStorage() })`, or the TC39 `AsyncContext` when it ships.
  **Where absent:** everything works except (a) the hook-nesting guard of F-ROUTE-05, so a unit that calls itself from its
  own `when` or `fallback` is routed normally and recurses (a documented deviation; `verify()` cannot detect it);
  (b) `withCallId()` throws `ConfigurationError`, and `{ callId }` per call is the portable form; (c) test scopes use the
  explicit runtime. Nothing else depends on it, because the injected `handoff` and `ctx` are explicit (P5).
- **Concurrency (F-CONC-01, INV-21).** `squishsum` and judge calls start their adapter requests together and `await
  Promise.all` over **only those promises**. All parsing, `accept()`, `validate`, `compare`, `fields`, `squawk`, and other
  callbacks run afterwards, one at a time, in sample order, on the caller's continuation, so they see the caller's
  `AsyncLocalStorage` store and never overlap each other. Rotation counts and the registry are plain `Map`s mutated
  synchronously on the single event-loop thread: no lock is needed. Core never starts a worker thread. Counts are not shared
  across isolates or processes, as in Ruby.

## 9. Inputs and files

`Image` and `Document` are classes (`Image.from(blob | bytes | url)`, `Document.from(...)`) that keep bytes in an ES `#private`
field. Their `toJSON`, `toString`, and `Symbol.for("nodejs.util.inspect.custom")` print a description with no bytes and no URL
query, and `structuredClone` cannot copy the private field (INV-15).

| Input | Read as |
|---|---|
| `Blob`, `File` (duck-typed: `arrayBuffer()`, `type`, `size`) | Image, Document, or text by `type` and a signature check. Size is checked from `.size` before reading. |
| `Uint8Array`, `ArrayBuffer` | Only when a known signature matches (PNG, JPEG, GIF, WebP, PDF). A text `string` is never read as a file. |
| `ReadableStream`, `AsyncIterable<Uint8Array>` | Read in chunks, stopping at most one byte past the limit. |
| `URL` with an image extension | An image URL. Squishling never downloads it. |
| A file path | Not recognized in core (a `string` is text). `Image.fromFile(path)` is in `@squishling/core/node`, so core stays free of `node:fs`. |

The pipeline is **normalize, sanitize, serialize** (INV-14), built on the caller's context before the first request. Plain
data means: JSON primitives, plain objects and arrays, `Date` (ISO string), `Set` (array), `Map` with string keys, errors
(`{ name, message }`), and `Image`/`Document`. `undefined` object properties are dropped, `undefined` array items,
`NaN`, `Infinity`, `bigint`, cycles, functions, and class instances are refused unless the class defines
`[toSquishling]()` (`Symbol.for("squishling.toSquishling")`), which wins over everything except `string`, `Image`, and
`Document`. Depth over 100 is `InputRejectedError`. Files serialize as `{ attached_image: N }` / `{ attached_document: N }`,
and adapters send only the media types they declare through `mediaTypes()`. Every refusal is one `InputRejectedError`
listing paths (identifier-shaped keys quoted, others masked as `[key]`), never values, bytes, or file names.

## 10. Observability

```ts
interface SquawkReport {
  output: string | null;
  metadata: SquawkMetadata;
  error: SquishlingError | null;
}

type Squawk = (report: SquawkReport) => void | Promise<void>;
```

- **`squawk`** and **`squawkOn`** follow the reference. `metadata` carries `label`, `attempt`, `attempts`, `final`, `repeated`,
  `model`, `provider`, `params`, `input` (sanitized), `usage`, `finishReason`, `role`, `sample`, `stopped`, `callId`,
  `requestId`, and the experiment/apprentice tags. It is awaited inline, and its exceptions propagate.
- **Stopped call (INV-13).** A budget or disagreement stop sends one final report (`stopped`, `final: true`, no output), even
  through an outer squished call.
- **Outer-loop agent (Extended).** `{ around(call, next): Promise<unknown>, report?, invalidOutput?, apprentice?, outcome?,
  experiment?, experimentEnded?, experimentRunning? }`. `around` wraps each request: `const usage = await next()`. `call`
  has metadata only (label, purpose, harness, role, model, `callId`, `requestId`, adapter), and `usage` has token counts. A
  hook is called only if defined, so a `report` method is the deliberate opt-in for output (INV-22). `squawk: false` also
  silences `report`.
- **OpenTelemetry (optional `@squishling/otel`).** An outer-loop agent that opens a span per request with the GenAI
  semantic-convention attributes (model, provider, token usage, `squishling.call_id`, `squishling.request_id`, step, role).
  It records **no prompt, input, or output** by default, since a span exporter is another place data leaves (INV-09). Spans
  nest under the caller's active span through OTel's own `AsyncLocalStorage` context manager.
- **Logger.** `logger: { debug, warn, error }` (a `console` or pino instance fits). Default is silent. Lines carry labels,
  steps, paths, and positions, never the response (F-OBS-06).

## 11. Testing

`@squishling/core/testing` is never imported by the main entry and needs no framework or mocking library (INV-25).

```ts
import { createSquishling } from "@squishling/core";
import { fail, fakeAdapter } from "@squishling/core/testing";
import { expect, it } from "vitest";

it("answers from the scripted adapter and records the prompt (F-TEST-01, F-TEST-03)", async () => {
  const fake = fakeAdapter(); // a real Adapter
  fake.step({ model: "claude-haiku-4-5" }).reply({ priority: "high", team: "api", note: null });
  fake.step({ model: "claude-haiku-4-5", attempt: 2 }).reply(fail("rateLimit", { retryAfter: 30 }));
  const rt = createSquishling({ adapter: fake }); // isolated, so no global state to reset
  const triage = rt.squish({
    // ... the unit under test
  });

  await triage({ ticketText: "API is down" }, { context: { customerTier: "enterprise" } });

  // the exact prompt; the request also has .input, .schema, .conversation, and .errors
  expect(fake.requests[0]?.system).toContain("Assign a priority");
});
```

- **Scripts** match by step, model, provider, adapter, attempt, sample, judge, apprentice, or arm. Replies are an object, a
  string, `null`, an `Error`, a `Reply` (model, usage), or `fail(intent)`. Intents: `serverError`, `overloaded`, `timeout`,
  `contextLength` (an `LLMError`); `rateLimit` (a `RateLimitError`); `badRequest`, `unauthorized`, `forbidden` (the
  `ConfigurationError` family).
- **Unscripted request** throws `UnscriptedRequestError`. It extends `Error` directly with `ProviderCallError` and
  `SetupError`, so `fallback` cannot absorb a test mistake.
- **Helpers:** `assertNoLlmCall(fn)`, `assertLlmCalls(n, fn)`, `forbidProviderCalls()` (a suite-wide guard installed as an
  adapter that throws), `stubResult`, `stubError`, `validateReply`, `fallbackFor`, `preview(unit, input)` (prompt and
  schema, no request), `validReplyFor`, `invalidReplyFor`.
- **For the default runtime:** `install(fake)` swaps `config.adapter` and `reset()` restores only what the helpers changed.
- **Optional `@squishling/vitest` (and `/jest`):** `expect(unit).toBeSquishlingValid()`, `expect(fake).toHaveMadeRequests(n)`,
  and a `setupFiles` entry that installs the guard and calls `reset()` in `afterEach`. They are thin wrappers over the
  framework-free helpers.

## 12. Verification

`verify()` makes no request and runs none of the user's callbacks (INV-20). It derives and lints every schema, resolves
settings and layering, checks `when`/`run`/`validate` presence rules, harness and adapter names, experiment-vs-apprentice
exclusion, `callId` declarations, and that `fields` name real top-level properties. It collects every problem.

```ts
const { ok, problems, warnings } = verify(); // all units registered in the default runtime
verify.assert(); // throws VerificationError with the whole report
```

- **Registry.** Units register in a `Set<WeakRef<Unit>>` on their runtime, so an HMR-reloaded module's old unit can be
  collected (a named unit replaced by a reload is dropped).
- **CI.** `npx squishling verify ./src/units/*.ts` dynamically imports the entries and calls `verify.assert()`. It exits
  non-zero with the problem list. It needs a TS-aware runner (Node 22.18+ native type stripping, `tsx`, Bun, or Deno).
  A vitest/jest test calling `verify.assert()` is equivalent.
- **Compile-time bonus.** Types reject `model` with `escalation`, `.optional()` outputs (`StrictOutput`), `handoff` outside
  `run`, `output` overrides in `handoff`, and a `run` return that does not fit `Candidate<Out>`; `fields` keys are
  `keyof Out`. These supplement `verify()` and never replace it, because units can be built dynamically.

## 13. Packaging and ecosystem

**Module format.** ESM-only (`"type": "module"`). Node 20.19+ and 22.12+ `require()` an ESM package without a flag, which
covers CommonJS consumers. A single copy avoids the dual-package hazard, which here would split `instanceof`, the adapter
registry, and `AsyncLocalStorage` identity. TypeScript 5+ with `moduleResolution: bundler | node16 | nodenext`. Also
published to JSR as TypeScript source for Deno and Bun.

**`package.json` sketch** (names TBD):

```json
{
  "name": "@squishling/core",
  "type": "module",
  "sideEffects": false,
  "engines": { "node": ">=20.19" },
  "files": ["dist"],
  "exports": {
    ".": "./dist/index.js",
    "./adapter": "./dist/adapter.js",
    "./openai-compatible": "./dist/openai-compatible.js",
    "./zod": "./dist/zod.js",
    "./valibot": "./dist/valibot.js",
    "./arktype": "./dist/arktype.js",
    "./testing": "./dist/testing.js",
    "./node": "./dist/node.js"
  },
  "imports": {
    "#als": {
      "node": "./dist/als.node.js",
      "bun": "./dist/als.node.js",
      "deno": "./dist/als.node.js",
      "default": "./dist/als.none.js"
    }
  },
  "bin": { "squishling": "./dist/cli.js" },
  "peerDependencies": {
    "zod": "^4",
    "valibot": "*",
    "@valibot/to-json-schema": "*",
    "arktype": "*"
  },
  "peerDependenciesMeta": {
    "zod": { "optional": true },
    "valibot": { "optional": true },
    "@valibot/to-json-schema": { "optional": true },
    "arktype": { "optional": true }
  }
}
```

Subpaths, in order: `.` is the engine; `./adapter` is what adapter authors need (`Adapter`, `Secret`, `httpFailure`,
`sanitizedCause`); `./openai-compatible` is the fetch-based adapter with zero dependencies; `./zod`, `./valibot`, and `./arktype` are
the converters; `./testing` is the fake adapter; `./node` holds `Image.fromFile` and the other `node:fs` helpers.

`sideEffects: false` plus one entry per concern keeps a Worker bundle to what it imports (target for the main entry:
about 15 kB minified and gzipped, to be measured; the fetch adapter and converters add only if imported). Nothing runs at import: no config is read, no env var, no `AsyncLocalStorage` created (see F-ADAPT-05:
configuration is read at resolution, never at load).

**The adapter.** `openaiCompatible({ baseUrl, apiKey, model?, headers?, structuredOutput?, allowInsecureHttp?, maxResponseBytes?,
totalTimeout?, fetch? })` uses global `fetch` and nothing else. `fetch` is injectable (tests, proxies, `undici` agents).
It refuses plain `http` to a non-loopback host (`localhost`, `127.0.0.0/8`, `[::1]`) unless `allowInsecureHttp`; sets
`redirect: "manual"` (a 3xx is a `ConfigurationError`, and a key never follows a redirect); sends `Accept-Encoding: identity`
and refuses any response with another `Content-Encoding`; reads the body through `getReader()` against a byte counter and
`AbortSignal.timeout(totalTimeout)`; and classifies a failure status even when the body is compressed or over the cap (the
body is cancelled unread). Credentials live in a `Secret`: a class with a `#value`, whose `toJSON`, `toString`, and inspect
hook print `[REDACTED]`, and whose value is readable only through `Secret.reveal()` exported from `/adapter`.

### Dependency budget

**Required runtime dependencies of `@squishling/core`: none.**

| Dependency | Status | Why | Alternative considered | Invariant it protects |
|---|---|---|---|---|
| Standard Schema interface | **Vendored type, not a package** | `input`/`context`/`output` accept any compliant library | Depend on `@standard-schema/spec` (types-only, but a package to install and version) | INV-26, goal 6 |
| JSON Schema validator | **None in core** | Library `validate` plus the in-house structural guard (5.3). The guard is closed-world: it covers only the keywords the strictness linter admits, and the linter refuses the rest | **Ajv**: uses `new Function` to compile, which fails on Workers and under strict CSP; about 100 kB and four dependencies. **`@cfworker/json-schema`**: eval-free and spec-complete, a fine choice, but a required dependency for a job the library already does. **Hand-rolled full validator**: rejected, since P10 calls a general validator the larger risk | INV-01, INV-05 |
| UUID | **Platform** (`crypto.randomUUID`) | Call ids | `uuid` | INV-12 |
| HTTP client | **Platform** (`fetch`) | OpenAI-compatible adapter | `undici`, `axios`, `openai` | INV-02, INV-26 |
| Regex | **Platform** (`RegExp`) | ECMA-262 `pattern` | `re2`, `ecma-regex` shims | INV-05 |
| Context storage | **Platform** (`AsyncLocalStorage`, injectable) | Routing state | `cls-hooked`, `zone.js` | INV-21 |
| Digest | **Platform** (`crypto.subtle`) | Experiment buckets | `js-sha256` | INV-11 |
| Secret, errors, strictness linter, structural guard, overlay, engine | **In-house** | Squishling-specific policy, about a thousand lines total | none | INV-01, INV-08, INV-27 |

| Optional package | Contents | Peer or dependency | Buys |
|---|---|---|---|
| `@squishling/core/zod` (subpath of core) | Converter using Zod 4's built-in `z.toJSONSchema`, plus a regex-flag check | optional peer `zod` | The most common path with no extra install. Zod 3 users use `withJsonSchema` or `zod/v4` |
| `@squishling/core/valibot`, `/arktype` | Converters | optional peers (`@valibot/to-json-schema`, `arktype`) | The same for those libraries |
| `@squishling/core/openai-compatible` | The initial scope's only provider adapter, on global `fetch`, built and maintained with core | none | OpenAI, Ollama, vLLM, LM Studio, Together, Groq, OpenRouter, LiteLLM, and any server that speaks Chat Completions. F-ADAPT-07 |
| `@squishling/json-schema` | `fromJsonSchema()`, a spec-complete eval-free interpreter for raw schemas with `if/then/else` and `dependent*` (candidate: `@cfworker/json-schema`) | dependency of that package only | F-SCHEMA-08/10 for raw schemas and the shared conformance suite. Ajv variant: `@squishling/json-schema/ajv` (Node only; needs `ajv-formats` to assert `format`) |
| `@squishling/otel` | Outer-loop agent emitting spans | peer `@opentelemetry/api` | Tracing |
| `@squishling/vitest`, `/jest` | Matchers and setup | peer `vitest` / `jest` | Convenience over framework-free helpers |
| `@squishling/next`, `/hono`, `/express` | `after()`/`waitUntil` runners for apprentice, `callId` from a request id header, env injection | peers of each framework | Serverless-safe background work |
| `@squishling/coolhand` | The Coolhand outer-loop agent | peer `coolhand` | Feedback and experiments |

**Supported adapters.** The initial scope is exactly one provider adapter.

| Adapter | Where | Status | Notes |
|---|---|---|---|
| **OpenAI-compatible** (F-ADAPT-07) | `@squishling/core/openai-compatible`, in the core package | Core, initial scope | Built and maintained with the implementation. Global `fetch`, zero dependencies |
| **Scripted test adapter** (F-TEST-01) | `@squishling/core/testing` | Core | A real `Adapter` (INV-25), not a provider adapter |
| **Your own** (F-ADAPT-01, F-ADAPT-03) | Yours | Core | One `complete` method, plus `registerAdapter` |
| **Vercel AI SDK** (F-ADAPT-08) | `@squishling/ai-sdk` | Later (Extended), on demand | Not in the initial scope, not planned for the first release |

**Later (not in the initial scope).** `@squishling/ai-sdk`, an adapter over a Vercel AI SDK `LanguageModel` with peer `ai`, is a
candidate if users ask for providers the OpenAI-compatible adapter does not reach. There is no commitment, and nothing in core
depends on it. The converters, `@squishling/otel`, the vitest and jest matchers, the framework helpers, and `@squishling/coolhand`
are optional packages, not adapters.

### Tooling and style

Everything here is **development-only**. None of it appears in `dependencies` or `peerDependencies`, and nothing changes the
Dependency budget above (INV-26, P10). The choices follow the ecosystem default per concern, in the shape the translation guide
requires.

| Concern | Choice | Strictness and thresholds | Why |
|---|---|---|---|
| Formatter | **Prettier 3**, check mode `prettier --check .` | 2-space indent, double quotes, semicolons, `trailingComma: "all"`, `printWidth: 100`, LF. `.editorconfig` states the same, and Prettier reads it. `docs/**/*.md` is in `.prettierignore` (prose and tables are not re-flowed), and `scripts/check-docs.ts` runs Prettier over every `ts` and `json` fence instead | The dominant TS formatter. Biome was considered and rejected: it has no type-aware lint rules, so ESLint would still be needed and two tools would overlap |
| Linter and static analysis | **ESLint** (flat config) with **typescript-eslint** `strictTypeChecked` and `stylisticTypeChecked`, `eslint-plugin-import-x`, `@eslint-community/eslint-plugin-eslint-comments`, `eslint-config-prettier` last | `--max-warnings 0`. `reportUnusedDisableDirectives: "error"`. `no-floating-promises`, `no-misused-promises`, and `only-throw-error` come with the preset and matter for an all-async API. `complexity` 10, `max-depth` 3. `no-restricted-imports` bans provider SDKs, HTTP clients, `ajv`, and `node:*` in `src/` outside `als.node.ts` and `node.ts` (INV-02, INV-26). Suppressions need a description (see Style conventions) | The strict, type-aware preset catches the mistakes this API invites (an unawaited `handoff`, a thrown non-`Error`), and the restricted-imports rule enforces the dependency budget mechanically |
| Type and nullability checking | **`tsc --noEmit`** on TypeScript 5.8+ (consumers need 5+) | `strict`, `exactOptionalPropertyTypes`, `noUncheckedIndexedAccess`, `noImplicitOverride`, `noPropertyAccessFromIndexSignature`, `noUnusedLocals`, `noUnusedParameters`, `verbatimModuleSyntax`, `isolatedDeclarations`, `erasableSyntaxOnly`. `skipLibCheck: false` | `undefined` versus `null` is part of the contract (F-LAYER-02), so optional properties must be exact. `erasableSyntaxOnly` keeps source runnable by Node type stripping (section 12), and `isolatedDeclarations` is what JSR needs |
| Test framework | **vitest**, `expect` assertions, `expectTypeOf` for type tests | Tests run on `fakeAdapter()` passed to `createSquishling({ adapter })`, so no global state and no network. `setupFiles` calls `forbidProviderCalls()` and `reset()` in `afterEach` (F-TEST-01, F-TEST-04). `typecheck.enabled: true` | Native ESM and TS, fast, and the same runner the optional `@squishling/vitest` package extends |
| Property or fuzz tests | **fast-check** (vitest integration) | Default 100 runs locally, 1,000 in the nightly job. A failing seed is committed as a regression case. Targets: the reply parser (fenced JSON, truncation), the structural guard against a dev-only Ajv oracle (INV-05), wire naming round-trips (5.4), `pattern` compilation, `Number.isSafeInteger` handling (F-SCHEMA-06), and the overlay laws (idempotent, `null` unsets) | These parse model output, so inputs the author did not think of are the real risk |
| Conformance runner | `test/conformance.test.ts`, `it.each` over `conformance/**/*.json`, the shared fixtures pinned as a git submodule at the spec version | Each fixture's `definition` is lowered to a unit, its `script` is loaded into a `fakeAdapter`, and the call's result, `squished`, `requests`, and `errors` are diffed against `expect`. The test is named by the fixture `id`. A second test fails if any Core `F-*` or `INV-*` ID in section 4 or 14 is in no fixture's `covers` and not in `conformance/waivers.json` with a reason | The suite is what keeps four implementations one product (guide section 8) |
| Coverage | **`@vitest/coverage-v8`** | Floors: statements 95, functions 95, lines 95, branches 90. Per-file floors are not set. A floor is never lowered to get green | V8 coverage needs no instrumentation step and matches what runs |
| Duplication and complexity | **jscpd** for duplication, ESLint `complexity` for complexity | jscpd: `minLines` 8, `minTokens` 80, `threshold` 1 (percent), over `src/`. ESLint: `complexity` 10, `max-depth` 3. Both fail CI | The equivalent of the Ruby repo's exhale gate, using tools already in the chain |
| Supply chain | **`package-lock.json`** committed, `npm ci` everywhere. **`npm audit`** and **osv-scanner** for vulnerabilities. **`license-checker-rseidelsohn`** for licenses. **knip** for unused files, exports, and dependencies. **publint** and **@arethetypeswrong/cli** on the packed tarball | `npm audit --omit=dev --audit-level=high` and `npm audit signatures` block a merge. osv-scanner runs on the lockfile nightly. Allowed licenses: MIT, Apache-2.0, ISC, BSD-2-Clause, BSD-3-Clause. A test fails if the packed `package.json` has a `dependencies` key (INV-26). `publint --strict` and `attw --profile esm-only` must be clean. Published with `npm publish --provenance` from CI | Zero runtime dependencies makes the audit nearly empty, so the checks that matter are the dev tree and the shape of the published package |
| CI matrix | GitHub Actions. **Node 20.19, 22, and 24** on Linux, plus Node 24 on macOS and Windows. **Bun** (latest) and **Deno** (2.x) smoke jobs. Optional **workerd** smoke | The smoke jobs install the packed tarball into a clean directory and run the fake-adapter conformance subset. The workerd job proves the no-`AsyncLocalStorage` path (section 8). Live provider tests (`npm run live`) are not in CI | The minimum and the latest of the supported runtimes, plus the other targets named at the top of this spec |
| One command | **`npm run check`** | Runs, in order, `format:check`, `lint`, `typecheck`, `build`, `test:cov`, `dup`, `knip`, `pack:check`, and `docs:check`. It stops at the first failure and needs no network or key | The implementation's `bundle exec rake` |

**Configuration sketch** (the key lines). `.editorconfig`:

```ini
root = true

[*]
charset = utf-8
end_of_line = lf
indent_style = space
indent_size = 2
max_line_length = 100
insert_final_newline = true
trim_trailing_whitespace = true

[*.md]
trim_trailing_whitespace = false
```

`.prettierrc.json`:

```json
{
  "printWidth": 100,
  "singleQuote": false,
  "trailingComma": "all",
  "semi": true,
  "tabWidth": 2,
  "endOfLine": "lf"
}
```

`tsconfig.json`:

```json
{
  "compilerOptions": {
    "target": "ES2022",
    "lib": ["ES2023", "DOM"],
    "module": "nodenext",
    "moduleResolution": "nodenext",
    "strict": true,
    "exactOptionalPropertyTypes": true,
    "noUncheckedIndexedAccess": true,
    "noImplicitOverride": true,
    "noPropertyAccessFromIndexSignature": true,
    "noFallthroughCasesInSwitch": true,
    "noUnusedLocals": true,
    "noUnusedParameters": true,
    "verbatimModuleSyntax": true,
    "declaration": true,
    "isolatedDeclarations": true,
    "erasableSyntaxOnly": true,
    "noUncheckedSideEffectImports": true,
    "skipLibCheck": false,
    "noEmit": true
  },
  "include": ["src", "test"]
}
```

`tsconfig.build.json` extends it with `noEmit: false`, `outDir: "dist"`, and `include: ["src"]`. The build is plain `tsc`, which keeps
one output file per source file, so the `exports` map above points at real files and `sideEffects: false` can tree-shake them. The
DOM lib supplies the `fetch`, `AbortSignal`, and `crypto` types only, and `no-restricted-globals` bans `window` and `document`.

`eslint.config.js`:

```js
import eslint from "@eslint/js";
import comments from "@eslint-community/eslint-plugin-eslint-comments/configs";
import prettier from "eslint-config-prettier";
import importX from "eslint-plugin-import-x";
import tseslint from "typescript-eslint";

const providerSdks = ["openai", "@anthropic-ai/*", "@google/*", "ajv", "axios", "undici", "uuid"];

export default tseslint.config(
  { ignores: ["dist", "coverage"] },
  eslint.configs.recommended,
  tseslint.configs.strictTypeChecked,
  tseslint.configs.stylisticTypeChecked,
  comments.recommended,
  {
    languageOptions: { parserOptions: { projectService: true } },
    linterOptions: { reportUnusedDisableDirectives: "error" },
    plugins: { "import-x": importX },
    rules: {
      "@eslint-community/eslint-comments/require-description": "error",
      "@typescript-eslint/ban-ts-comment": [
        "error",
        { "ts-expect-error": "allow-with-description", minimumDescriptionLength: 10 },
      ],
      "@typescript-eslint/naming-convention": [
        "error",
        { selector: "default", format: ["camelCase"] },
        { selector: "variable", modifiers: ["const"], format: ["camelCase", "UPPER_CASE"] },
        { selector: "typeLike", format: ["PascalCase"] },
        { selector: ["property", "import"], modifiers: ["requiresQuotes"], format: null },
        { selector: "parameter", modifiers: ["unused"], format: null },
      ],
      "@typescript-eslint/consistent-type-imports": ["error", { fixStyle: "inline-type-imports" }],
      complexity: ["error", 10],
      "import-x/no-default-export": "error",
      "import-x/order": ["error", { alphabetize: { order: "asc" } }],
      "max-depth": ["error", 3],
      "sort-imports": ["error", { ignoreDeclarationSort: true }],
    },
  },
  {
    // core imports no provider SDK, HTTP client, or node:* module (INV-02, INV-26)
    files: ["src/**/*.ts"],
    ignores: ["src/als.node.ts", "src/node.ts"],
    rules: {
      "no-restricted-globals": ["error", "window", "document"],
      "no-restricted-imports": ["error", { patterns: ["node:*", ...providerSdks] }],
    },
  },
  {
    files: ["*.config.*"],
    extends: [tseslint.configs.disableTypeChecked],
    rules: { "import-x/no-default-export": "off" },
  },
  prettier,
);
```

`vitest.config.ts`:

```ts
import { defineConfig } from "vitest/config";

export default defineConfig({
  test: {
    include: ["test/**/*.test.ts"],
    setupFiles: ["test/setup.ts"],
    typecheck: { enabled: true },
    coverage: {
      provider: "v8",
      include: ["src/**/*.ts"],
      thresholds: { statements: 95, branches: 90, functions: 95, lines: 95 },
    },
  },
});
```

`.jscpd.json`:

```json
{ "path": ["src"], "minLines": 8, "minTokens": 80, "threshold": 1, "gitignore": true }
```

The one-command definition, in `package.json`:

```json
{
  "scripts": {
    "format:check": "prettier --check .",
    "lint": "eslint . --max-warnings 0",
    "typecheck": "tsc --noEmit",
    "build": "tsc -p tsconfig.build.json",
    "test": "vitest run",
    "test:cov": "vitest run --coverage",
    "dup": "jscpd",
    "knip": "knip",
    "pack:check": "publint --strict && attw --pack . --profile esm-only",
    "docs:check": "tsx scripts/check-docs.ts",
    "audit:deps": "npm audit --omit=dev --audit-level=high && npm audit signatures",
    "live": "tsx examples/run-all.ts",
    "check": "npm run format:check && npm run lint && npm run typecheck && npm run build && npm run test:cov && npm run dup && npm run knip && npm run pack:check && npm run docs:check"
  }
}
```

`audit:deps` runs in CI beside `check` because it needs the network, and `live` is run by hand before a release, as Ruby's
`examples/` are. `docs:check` extracts each complete `ts` fence from `README.md` and `docs/`, formats it with Prettier, and
compiles it with `tsc` against the built package, so a snippet cannot rot. A fence with an elision (`// ...`) is formatted but
not compiled.

**Style conventions** (the parts specific to this API):

- **Units and labels.** A unit is a `camelCase` verb phrase (`triageTicket`, `readInvoice`) exported by name, and its `name` is
  `"<Subject>.<verb>"` with a `PascalCase` subject (`"TicketTriager.call"`), the same label the Ruby gem and the other implementations
  use, so a label means one thing in `squawk` and in the conformance fixtures. Schemas are `camelCase` values with a `Schema`
  suffix (`triageOutputSchema`), and their types are `PascalCase` and inferred (`type TriageOutput = z.infer<typeof
  triageOutputSchema>`). Files are `kebab-case`. There are no default exports (`import-x/no-default-export`), and builtins are
  imported with the `node:` prefix.
- **Wire names.** TypeScript identifiers are `camelCase` only (`@typescript-eslint/naming-convention`, which allows a quoted
  property that needs quotes). `snake_case` appears in three places: the JSON in `conformance/`, an `x-squishling-wire` override,
  and a schema under `naming: "asDeclared"`. A test never hand-writes a wire name where `ticketText` -> `ticket_text` would do.
- **Optional properties.** A caller-facing option is written `name?: T | undefined`, so that a consumer who turns on
  `exactOptionalPropertyTypes` can still pass `undefined` for "not set" (F-LAYER-02). `null` is written only where it means
  "unset an inherited value". Output-side types such as `RateLimitError.retryAfter` use plain `?:`.
- **Imports.** Sorted by `import-x/order` (alphabetical within a group) and `sort-imports` for the named members, with type-only
  names written `import { type Out }` (`verbatimModuleSyntax`). Source files import with the `.js` extension.
- **Errors.** Every class ends in `Error` and extends `SquishlingError` (or `Error` for test support, INV-25). Only `Error`
  objects are thrown (`only-throw-error`).
- **Test names.** `describe` names the unit's label or the module, and each `it` is a sentence that states the behavior and ends
  with the IDs it covers in parentheses, such as `it("skips the rest of a step on a rate limit (F-FAIL-03, INV-03)")`, so a
  `grep` for an ID finds its tests. Conformance cases are named by fixture `id`.
- **Suppressions are rare and explained.** `// eslint-disable-next-line <rule> -- <reason, and the INV or F ID if one applies>`
  (`require-description`), and `// @ts-expect-error -- <reason>` of at least 10 characters. `@ts-ignore`, `@ts-nocheck`, and
  file-wide disables are not used, an unused directive is an error, and no `any` or `!` appears without one. A suppression is
  never the way to pass a failing test.
- **Never** delete an assertion, skip a test (`it.skip`, `it.todo` left in), or catch and swallow an error to get green.

## 14. Invariant conformance

| ID | How this design satisfies it |
|---|---|
| INV-01 | The strictness linter runs on every derived or raw schema as it will be sent: all keys required, `additionalProperties: false`, everywhere including `$defs`, branches, and `$ref` targets. `.optional()` and `.default()` are refused, there is no `strict` flag, and a `ConfigurationError` names paths. |
| INV-02 | Only `Adapter` implementations (including `openaiCompatible`) touch `fetch` or an SDK. Core imports neither. Adapters are plain objects with no instance state, and built-ins and custom ones share `registerAdapter`. |
| INV-03 | Adapters return only taxonomy classes, using the shared `httpFailure` helper. The engine branches on `instanceof` and never reads a status, code, or message. |
| INV-04 | `run` returns, handoff results, and `fallback` returns all go through `accept()`, the same function a model reply goes through. The result is parsed output, never the raw value. |
| INV-05 | `accept()` runs a structural guard plus the schema library's validation on every candidate. Refinements and conditionals are local-only. `pattern` compiles with a native `RegExp` in unicode mode at build time. |
| INV-06 | Attempts exist only as `attempts` on steps. `model` and `escalation` are mutually exclusive by type and at runtime, and levels replace rather than merge. |
| INV-07 | The budget is checked before each request against the call's own tally, and an in-flight `fetch` is never aborted by it (only a caller's `signal` can). |
| INV-08 | One `SquishlingError` base. Callbacks' exceptions and `signal.reason` propagate unwrapped. |
| INV-09 | Output leaves only through `InvalidOutputError.raw` (non-enumerable), `squawk`, an agent's `report`, and an apprentice's `report`. Messages and logs carry paths and positions. Library schema messages are `modelDerived` and kept out of `message`. |
| INV-10 | The apprentice runs after `run`'s result is computed and is wrapped in a catch that sends every failure to `report({ error })`. The caller gets `run`'s value. A runner is given `structuredClone`d copies. |
| INV-11 | The challenger key set excludes types, `fields`, `validate`, `fallback`, `when`, `squawk`, `callId`, and `sanitize`. Assignment is a pure digest of key and unit. A failing challenger reverts to the champion and the experiment never raises into the call. |
| INV-12 | `crypto.randomUUID()` gives the call id and each request gets `<callId>.<n>` from a synchronous counter. The id goes to agents, `squawk`, and reports, never to the provider. |
| INV-13 | The invoker sends one final report on `BudgetExhaustedError` or `DisagreementError`, marked as reported so an outer call does not repeat it. |
| INV-14 | `buildPayload` is the only path to the provider: normalize, then sanitize (every level, none switchable), then serialize. One `InputRejectedError`, with paths and no values. |
| INV-15 | Bytes sit in `#private` fields. `toJSON`, `toString`, inspect, and `structuredClone` never carry them, and they leave only inside an adapter's request. |
| INV-16 | Only the declared `context` schema's parsed keys, the arguments, and explicit `handoff` context leave. Non-plain objects are `ConfigurationError` unless `[toSquishling]()` exists. |
| INV-17 | `defaultCache` is `"system"`: the cache point ends the system prompt, and `true` is an opt-in. |
| INV-18 | A reserved-key set (camelCase and snake_case) is refused in `params` at declaration, and a `cacheControl` param is refused by adapters that own `cache`. |
| INV-19 | The function form has no host to shadow (unit properties are defined on a fresh function object). Class sugar checks every hook and unit-surface name at construction and raises `ConfigurationError`. |
| INV-20 | `verify()` derives and lints schemas and reads settings. It calls no adapter and invokes no `when`, `run`, `validate`, purpose callable, or `fields` rule. |
| INV-21 | Routing state is `AsyncLocalStorage`-scoped. Samples overlap only as adapter promises, and every callback runs afterwards on the caller's continuation, serially. Core starts no worker threads. |
| INV-22 | `around(call, next)` gets metadata and `Usage`. An agent receives output only through a `report` it defines, and `squawk: false` silences it. |
| INV-23 | `fallback` is the only fallback. A harness returns only a branded result its `Run` produced, and `rescue` is `handoff` from `run` only. A `SquishlingError` is never rescued. |
| INV-24 | `ConfigurationError` and `InputRejectedError` are excluded from retry, escalation, `fallback`, and challenger revert (except the one transformed-input refusal named by the reference). |
| INV-25 | `@squishling/core/testing` has no framework dependency. The fake is a real `Adapter`, and its errors extend `Error`, not `SquishlingError`. |
| INV-26 | Zero required runtime dependencies. No provider SDK, HTTP client, or schema library is required. Dev-only tools (Ajv for differential tests, vitest, fast-check, Prettier, ESLint, tsc; see "Tooling and style" in section 13) are not in the package. |
| INV-27 | `Secret` holds credentials in a `#private` field. Errors carry class and status only, adapters never copy a provider body or message into one, and `cause` is sanitized unless `keepCause`. |

## 15. Deviations from Ruby, and open questions

**Deviations** (a changed semantic; every one is a conformance-suite note):

1. **Callbacks take `(subject, ctx)` objects.** No keyword introspection (P5). `squawk` receives the whole object.
2. **`when`, `run`, `validate`, `fallback` receive the schema-parsed input,** not the raw arguments, when `input` is a real
   schema with a transform or default. The LLM path builds its payload (sanitized, serialized) from that **same parsed input**, so the model and `run` see one value. A schema without transforms or defaults makes parsed and raw identical.
3. **Field rules sit beside the schema** (`fields:`), not inside it (F-VALID-02).
4. **No `result()` builder, no `NotImplementedError` route, no `squish!` outside `run`** (F-DECL-11, F-ROUTE-02,
   F-ROUTE-03). Each is replaced by a scope-enforced equivalent.
5. **Plain frozen objects** instead of `Data` classes. The `squished?` flag moves to `detailed()` (P12).
6. **Without `AsyncLocalStorage`, F-ROUTE-05's hook-nesting guard does not run** (section 8).
7. **Integers past 2^53-1 are refused** (F-SCHEMA-06), because `JSON.parse` is lossy.
8. **Library-origin schema messages are `modelDerived`** and kept out of `message` (5.5), a conservative reading of F-FAIL-09.
9. **`capture_context` / `with_context` (F-ADAPT-01) are dropped,** since there are no worker threads to bridge.
10. **A unit needs a `name`.** It is the label and the rotation key, and a variable name is unavailable at runtime.
11. **Objects the library does not close are closed** (5.2) when the schema is library-derived, where Ruby's DSL always emitted a closed object. A raw schema is refused, not repaired.
12. **Abort is not an `LLMError`** and never reaches `fallback`.

**Open questions** (each has a recommendation):

1. **Converter registration vs auto-detection.** Registering a converter is one line but easy to forget, and the error
   message is the only guide. *Recommend* keeping it explicit now and adopting the Standard JSON Schema extension (route 2)
   as soon as Zod, Valibot, and ArkType all ship it. Verify its current status in the spike, which would remove the
   converter step for most users.
2. **Raw-schema interpreter** for `@squishling/json-schema`: `@cfworker/json-schema`, Ajv standalone, or in-house.
   *Recommend* the cfworker-class interpreter (eval-free), with the differential test against Ajv, and measuring its
   `pattern`, `$ref`, and `format` assertion behavior against the shared conformance fixtures first.
3. **Default wire naming.** `snakeCase` matches the shared wire (P11), but surprises a camelCase-only team that inspects
   prompts. *Recommend* keeping the default for cross-implementation parity and making `squishling verify --print-wire` show the map.
4. **ESM-only.** Jest in CommonJS mode needs `require(esm)` support (Node 20.19+) or a transform. *Recommend* ESM-only and
   documenting the Jest setup. Revisit if adoption data says otherwise.
5. **Callable fingerprints.** The reference (F-EXP-02) now fixes the arm-assignment hash (SHA-256 via `crypto.subtle`, the first
   4 bytes read big-endian as a uint32, mod 10000) and the fingerprint digest. A callable is fingerprinted by its definition
   site, which is not portable. *Recommend* that the TS implementation fingerprint declarative settings only, and take an author-supplied
   `name` for a callable that should count as part of the treatment.
6. **`run` return type.** `Candidate<Out>` (the schema's input type) allows returning what the model would return and is
   consistent with transforms. `Out` would be friendlier for the simple case. *Recommend* `Candidate`, which equals `Out`
   when there are no transforms.
7. **A non-throwing API** (`unit.safe()` returning `{ ok, value | error }`). Many TS teams prefer it. *Recommend* adding it
   after 1.0, as the guide allows it only in addition to exceptions.
8. **Is class sugar worth shipping?** It adds a second surface to document and test. *Recommend* shipping it as Extended
   only if early users ask for `extends`-style inheritance, since `.with` and `.extend` cover the layering.
9. **Regex flags in the Zod bridge.** Detecting flags depends on Zod's internals, which is not a stable API. *Recommend* a
   spike, and if there is no stable hook, document that flagged regexes are unsupported and rely on the local library check.
10. **Vercel AI SDK adapter shape (relevant only if a later adapter is built).** It is not in the initial scope (F-ADAPT-08 is
    Extended). If one is ever built, AI SDK major versions change fast, so *recommend* pinning its peer range tightly
    and versioning it apart from core.
