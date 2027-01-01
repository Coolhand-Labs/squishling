# Security

Squishling sends text to a model and reads text back, so most of its security is about **how it reads things it
doesn't control**. The design follows [language-theoretic security](https://langsec.org) (LangSec): define what input
is acceptable as an explicit grammar, recognize it completely before anything acts on it, and reject the rest.

This page says what Squishling enforces, where, and (just as important) what it can't promise. To report a
vulnerability, see [SECURITY.md](../SECURITY.md).

## The short version

- **A reply is recognized before it is used.** Model output is parsed, validated against a strict JSON Schema, and
  typed. Only then do your validation rules (`squish_validate`, field `validate:` rules) see it. The [named channels](#output-leaves-the-process-only-through-named-channels) can also see a reply that failed.
- **Model text is data, never code.** Nothing Squishling reads from a model or provider is evaluated.
- **Recognizers are bounded and fail closed.** The built-in OpenAI-compatible adapter caps response size and time, JSON
  nesting is limited, guard patterns are timed out, and token budgets are available ([details](#bounded-and-fail-closed)).
- **Both paths return one type.** Your hardened code's return goes through the same schema.
- **What can't be checked is said out loud.** A reply can be valid and still carry a hostile string
  ([limits](#limits-and-known-exceptions)).

## LangSec, applied

| Tenet | What Squishling does | Where |
|---|---|---|
| Recognize before processing | Parse, then validate, then build the typed result; only then run developer rules. No shotgun parsing. | `OutputCheck`, `Schema#validate`/`#build` |
| Least-power grammar | Output is strict JSON Schema: every key required, `additionalProperties: false`, no `strict: false`. A raw schema that breaks this is a `ConfigurationError`. | `Schema`, `SchemaStrictness`, `Schema::Structure` |
| Reject, don't repair | Output outside the schema is invalid output, retried or escalated, not patched up. One exception today: a reply wrapped in a markdown code fence is unwrapped ([#286](https://github.com/Coolhand-Labs/squishling/issues/286)). | `OutputCheck` |
| One reading of the bytes | `pattern` is ECMA-262 (so `^`/`$` anchor the whole string, never a line); values JSON can't represent (`Infinity`, invalid UTF-8) are invalid; integral floats type the same on both paths. | `Schema::REGEXP_RESOLVER`, `Schema::Patterns`, `IntegerValues` |
| Bounded recognizers | The OpenAI-compatible adapter's response size and time caps and refusal of compressed responses, a nesting limit, regexp timeouts in guards, optional token budgets. | `Adapters::OpenAICompatible`, `Guards::MATCH_TIMEOUT`, `Budget` |
| Same grammar on every path | A hardened return is validated and typed like an LLM reply; under `both_paths` it also goes through your rules. | `HardenedPath`, [failure handling](failures.md) |
| Errors don't echo input | Messages carry positions and schema paths, not the value. Input keys, file bytes, URLs, API keys and provider messages stay out. Exceptions are listed under [output channels](#output-leaves-the-process-only-through-named-channels). | `InvalidOutputError`, `Concealed`, `Secret` |

### Output: the recognizer

A reply is checked in a fixed order (`lib/squishling/output_check.rb`):

1. Reject invalid encoding and empty output.
2. Unwrap a markdown code fence if there is one ([#286](https://github.com/Coolhand-Labs/squishling/issues/286)), then parse JSON.
   A syntax error reports its line and column when the `json` version's message has them, and never the text.
3. Reject values JSON can't round-trip.
4. Validate against the schema built from `output_schema`, including the local-only conditional keywords
   (`if`/`then`/`else`, `dependentRequired`, `dependentSchemas`), which are never sent to the provider.
5. Build the typed result.
6. Run the field `validate:` rules, then `squish_validate`.

An adapter that already parsed the reply (RubyLLM does) hands over a Hash, which skips steps 1 and 2; a judge's verdict stops
after step 5. Step 6 is the only place your code touches the reply, and it runs on an already-typed value. Adapters don't validate
structured output and not every provider enforces strict mode, so this local check is the guarantee, not the
provider's. See [schemas](schemas.md).

### Output is never evaluated

No code path runs `eval`, `Marshal.load`, or `YAML.load` on model or provider text. The dynamic evaluation in `lib/`
is the code you supply: DSL blocks (`squish_experiment`, `output_schema_override`, schema classes) and the procs you
declare (guards, `squish_validate`, `validate:` rules, `call_id:`), run on the reply's typed value or on your own
inputs. Enforcement by test is tracked in [#289](https://github.com/Coolhand-Labs/squishling/issues/289).

### Bounded and fail-closed

| Bound | Default | On breach |
|---|---|---|
| Response size (`max_response_bytes`, OpenAI-compatible adapter; the RubyLLM and custom adapters set their own) | 8 MiB | non-retried `LLMError` naming the limit |
| Response time (`total_timeout`, OpenAI-compatible adapter) | open + 2 x read timeout (250 s with the defaults) | non-retried `LLMError` naming the limit |
| Compressed response | refused | non-retried `LLMError` |
| JSON nesting | about 100 levels (input and output) | invalid output / `InputRejectedError` |
| Guard `known:` pattern match | 1 second per pattern and line | the call goes to the LLM |
| Tokens per call (`max_total_*_tokens`) | off | `BudgetExhaustedError` |
| Files (`max_files`, `max_file_bytes`, `max_total_file_bytes`) | see [configuration](configuration.md) | `InputRejectedError` |

A failure status is classified by its status even when its body was compressed or too large, so a bound never turns a
credentials or endpoint mistake into a retried error.

### Inputs: one pipeline

Everything sent to a model passes through the same three steps (`Payload.build`): normalize (files recognized by
shape), sanitize (`squish_sanitize`, none can be switched off), serialize (files become placeholders). A refusal is one
`InputRejectedError` listing each problem by path, and never carries a value. Objects that aren't plain data are
refused unless they define `to_squishling`, so a model's whole attribute set can't leak by accident. Only named
context leaves the process: method arguments, `squish_context`, `squish!`'s `context:`. See [inputs](inputs.md).

### Output leaves the process only through named channels

Model output is never logged or put in an error message by default. It leaves through `InvalidOutputError#raw`, the opt-in
`squawk` hook, an outer-loop agent's own `report` method, and an apprentice's opt-in `report:` hook. Two messages can
still quote something the model chose or you wrote: a model-chosen extra key name in `InvalidOutputError#error_details`
(tagged `model_derived?`), and your own `squish_validate` and `validate:` messages. The RubyLLM adapter's
`keep_cause: true` keeps the provider's original exception, which is your opt-in. `squawk` and `report` metadata also carry the
sanitized input. With the Coolhand gem configured, each rejection message is sent to Coolhand as feedback unless
`coolhand_rejection_feedback` is false, and a reverted experiment's exposure carries an error message.

## Limits and known exceptions

LangSec's hardest limit applies here: **the consumer of the text Squishling sends is a language model, which has no
grammar.** Squishling can recognize what comes back; it can't make the model obey an input boundary. These are stated,
not hidden.

| | What it means | Status |
|---|---|---|
| Prompt injection | Input can carry instructions the model follows. Mitigations: named context only, sanitizers, strict output, validation as the guarantee. None prevents it. | Structural limit |
| Free-text fields | A `string` field with no `enum`/`pattern`/`maxLength` accepts any string, including an injected instruction or markup. The schema recognizes the type, not the intent. Treat such a field as untrusted at every sink. | [#288](https://github.com/Coolhand-Labs/squishling/issues/288) |
| Code-fence tolerance | A reply wrapped in a markdown code fence is accepted today, a leniency beyond strict JSON. Becoming opt-in. | [#286](https://github.com/Coolhand-Labs/squishling/issues/286) |
| Duplicate JSON keys | Rejected only on `json` 3.0 and later, and the gem doesn't yet require that version, so an older default `json` keeps the last value. | [#285](https://github.com/Coolhand-Labs/squishling/issues/285) |
| Raw vs. sanitized input | Sanitizers run on what goes to the model. Your hardened code, `squish_when`, and `squish_fallback` get the input as passed, so the two paths read different views of it. | [#287](https://github.com/Coolhand-Labs/squishling/issues/287) |
| Your own rules | `squish_validate` and `validate:` are arbitrary Ruby. Squishling runs them after recognition; it can't say what they accept. | By design |
| Regexp time in schemas | A developer-written `pattern` using a backreference can run long on a hostile string (guard patterns are timed out; schema patterns aren't yet). | [#228](https://github.com/Coolhand-Labs/squishling/issues/228) |

## OWASP Top 10 for LLM Applications

A rough mapping to the [OWASP Top 10 for LLM Applications](https://genai.owasp.org/llm-top-10/). "Partial" means
Squishling narrows the risk but an application still owns the rest. Check OWASP's current list for names and numbering,
which change between editions.

| Risk | Squishling's part | Coverage |
|---|---|---|
| Prompt injection | Named-context-only input, sanitizers, strict output schema, validation before use. Can't stop a model following injected text. | Partial |
| Improper output handling | Output is parsed, schema-validated, and typed before anything uses it; never evaluated. Free-text fields remain the application's to handle at the sink. | Strong, with the free-text limit |
| Sensitive information disclosure | `squish_sanitize` on everything sent; no wholesale object serialization; errors, logs and `cause` chains carry no input values or provider text; file bytes and credentials are concealed. Output leaves only through the [named channels](#output-leaves-the-process-only-through-named-channels). | Strong for what leaves through Squishling |
| Excessive agency | Squishling gives the model no tools and no side effects; it returns data your code then uses. `tools` is a reserved param key, so a tool definition can't be passed through `params:` (other provider-side switches aren't blocked). | Strong by default |
| Unbounded consumption | Retry and escalation caps, per-call token budgets, response size and time caps. | Strong per call; no cross-call limits |
| Supply chain | Two runtime dependencies (`schematist`, `json_schemer`), no provider SDK or HTTP client gem, `ruby_llm` optional. Releases publish through RubyGems Trusted Publishing. | Strong |

## Further reading

- [Security Applications of Formal Language Theory](https://www.cs.dartmouth.edu/~sergey/langsec/papers/langsec-tr.pdf)
  (Sassaman et al., the 2011 LangSec report)
- [LangSec](https://langsec.org) and the [Wikipedia overview](https://en.wikipedia.org/wiki/Language-Theoretic_Security)
- [AI security as LangSec](https://langsechq.gitlab.io/spw25/papers/vonHippel-ai-security-langsec.pdf) (von Hippel and
  Miyazono, LangSec Workshop 2025): why structured output and tool use are the LLM parsing problems
- [Constrained decoding attacks](https://arxiv.org/abs/2503.24191): how a structured-output grammar can itself be used
  against a model

For contributors: the rules this page rests on are the "Input handling (LangSec)" section of `AGENTS.md`.
