# Squishling for Python: implementation spec

The Python implementation of Squishling, specified against the [Ruby reference](ruby-reference.md) and the
[translation guide](translation-guide.md). Feature IDs (`F-AREA-NN`) and invariant IDs (`INV-NN`) are the reference's.
Code is **illustrative**: it fixes the shape of the API, not every keyword. The PyPI distribution name is TBD
(`squishling` is used throughout), and so is the import path's final spelling.

Decisions in one paragraph: the unit is a **decorated, typed function** whose docstring is the purpose, whose
signature is the input, and whose return annotation is the schema. A `Unit` class form carries shared policy,
inheritance, and instance state. Results are the user's own **frozen dataclasses** (Pydantic v2 models and `TypedDict`
are first-class front ends). The core is `async`-first, with a blocking twin driven without an event loop. The only
required dependency is `jsonschema`. The one provider adapter in the initial scope, the native OpenAI-compatible one, is
built and maintained with the implementation, in core, on the standard library. Frameworks, test runners, and any other
adapter are separate packages.

## 1. Design goals and idioms

| Goal | What it means in Python |
|---|---|
| Native | Decorators, type hints, `dataclasses`, `Protocol`, `contextvars`, `logging`, `pytest`, entry points. No metaclass magic beyond `__init_subclass__`. |
| One atomic unit | The decorated function owns purpose (docstring), schema (return annotation), inputs (signature), routing (body, `.when`), policy (`@squish(...)`), and failure handling (`.fallback`, `.validate`). |
| Readable | A reader sees the contract in the `def` line and the docstring. "Is the LLM used?" is answered by the body (empty means always) and `.when`. |
| Ecosystem | `mypy`/`pyright` see real signatures (`ParamSpec`). Results are valid FastAPI `response_model`s and Pydantic fields. `logging` is the log sink and OpenTelemetry is an optional package. |
| Faithful | The strict-schema, error, and secrecy invariants (section 14) are enforced by one engine below the decorator, never by the front end. |
| Lean | One required dependency (section 13). |

**Idioms adopted, each in place of a Ruby mechanism**

- *Declaration by decoration.* `@squish(...)` on a function. Companions are decorators on the resulting unit
  (`@triage.when`, `.validate`, `.fallback`), the way `@property.setter` and `@functools.singledispatch.register` work.
- *The type is the schema* (P4). The return annotation is the schema. Parameter annotations are documentation to the
  reader and to the type checker. The wire sends their values as JSON.
- *Explicit over ambient* (P5). `squish!` becomes a `Handoff` object injected as the first parameter. Keyword-introspected
  procs become callbacks that receive the inputs as **keywords filtered to the names they declare**, the way pytest
  fixtures and FastAPI dependencies do.
- *Async-first, sync-twin.* `async def` is primary. A `def` unit is blocking. Either color can be called the other way
  (section 8).
- *Frozen configuration objects.* `Step`, `Cache`, `Rescue`, harnesses, and `Config` are frozen dataclasses that
  validate in `__post_init__`, so a mistake is a `ConfigurationError` at import time.
- *Plugins by entry points.* Adapters and harnesses register through the same `register_*` call. Installed packages
  announce themselves through the `squishling.adapters` entry-point group (INV-02). The built-in OpenAI-compatible
  adapter uses the same registry (no private path).
- *Naming.* `snake_case` everywhere, including the wire (P11). The `squish_` prefix is dropped because the unit is the
  namespace (`when`, `validate`, `fallback`). Brand words stay: `squish`, `squawk`, `harness`, `apprentice`,
  `experiment`, `escalation`.

Public surface, in one import statement:

```python
from squishling import (
    Cache,
    ConfigurationError,
    Context,
    Document,
    Escalation,
    Handoff,
    Image,
    InputRejectedError,
    InvalidOutputError,
    JudgedSquishsum,
    Judgment,
    LLMError,
    Meta,
    RateLimitError,
    Rescue,
    SquawkOn,
    Squished,
    SquishlingError,
    Squishsum,
    Step,
    Unit,
    configure,
    record_outcome,
    squish,
    verify,
    with_call_id,
)
```

## 2. The atomic unit

### Decision

**A unit is a typed function decorated with `@squish(...)`.** The resulting object (a `SquishedFunction`) is callable
with the function's own signature, keeps `__name__`, `__doc__`, and `__signature__` (so `inspect`, IDEs, and FastAPI
see the inputs), and exposes the companions and the frozen `Definition` (`unit.definition`).

```python
@squish(model="claude-sonnet-5-5")
async def classify(text: str) -> Label:
    """Classify the text."""
```

**Rationale.** The test in the translation guide is "can one reader see the purpose, the schema, when the LLM is used,
and what happens on failure, in one place?" In Python the function is the smallest construct that carries all of it
without indirection: the signature *is* the input, the return annotation *is* the schema, the docstring *is* the
purpose, and the body *is* the hardened path. A class would add `self` and `__init__` to every unit that has no
state, and Python developers reach for a class only when there is state or inheritance. So the class is the second
form, not the first.

How "no implementation" is recognized (F-ROUTE-02): a body that is only a docstring, `...`, `pass`, or a direct
`raise NotImplementedError` (with or without a call). The check compares the function's bytecode instruction names
(`dis`, ignoring constants and line numbers) with those of reference stubs compiled by the same interpreter at import.
It needs no source and survives `-OO` docstring stripping. A `raise NotImplementedError` from a helper the body calls
is a bug and propagates, as in Ruby.

**The purpose** is `purpose="..."` (a string, or a callable of the inputs), else the docstring. Everything in the
docstring is sent to the provider, so a unit with a docstring meant for humans only should pass `purpose=`. With `-OO`
the docstring is `None`, and a unit with no purpose raises `ConfigurationError` at decoration, never silently at the
first call.

### Shared policy and inheritance: the `Unit` class form

Two constructs share policy, both lowering to the same `Definition` layer ("class level" in F-LAYER):

```python
# Function form: a pre-configured decorator.
support = squish.defaults(
    escalation=[Step("claude-haiku-4-5", attempts=2), "claude-sonnet-5-5"],
    params={"temperature": 0},
    max_total_output_tokens=25_000,
)


# The same keyword surface as @squish.
@support
async def summarize(text: str) -> Summary: ...
```

```python
class SupportUnit(
    Unit,
    escalation=[Step("claude-haiku-4-5", attempts=2), "claude-sonnet-5-5"],
    params={"temperature": 0},
    max_total_output_tokens=25_000,
):
    """Policy shared by every support unit."""


class TicketTriager(SupportUnit, context=("customer_tier",)):
    def __init__(self, customer_tier: str) -> None:
        self.customer_tier = customer_tier

    @squish
    async def triage(self, ticket_text: str) -> Triage:
        """Assign a priority and a team to a support ticket."""

    @triage.validate
    def enterprise_never_low(self, result: Triage, **_: object) -> str | None:
        if self.customer_tier == "enterprise" and result.priority == "low":
            return "enterprise tickets are never low"
        return None


async def demo() -> None:
    reply = await TicketTriager(customer_tier="enterprise").triage(
        ticket_text="Checkout is down"
    )
    assert reply.priority == "high"
```

- Class keyword arguments are the F-DECL-07 settings. They are typed with `Unpack[ClassSettings]`, so a typo is a type
  error as well as a `ConfigurationError` at class creation.
- Each `@squish` method of a `Unit` is an entry point (F-DECL-05). A method named `__call__` is the default entry
  point, so `unit(...)` works.
- Subclasses inherit everything per F-LAYER-06. An override that calls `super().triage(...)` is one call (F-ROUTE-05):
  the router sees the same receiver and method name arriving through a different unit object and runs only the
  implementation. Recursion arrives through the same unit object and is routed on its own.
- **Instance state and `squish_context` (F-DECL-06, INV-16).** In the class form, `context=("customer_tier",)` names
  the attributes sent under `"context"`. Only named attributes are read, never `vars(self)`. In the function form there
  is no instance, so state is an explicit parameter marked `Context[T]` (an `Annotated` alias). The caller passes it,
  it travels under `"context"` on the wire, and callbacks receive it by keyword. For a stateful function unit, bind
  with `functools.partial` or a closure.
- Callbacks in a class are ordinary methods and run against the instance, as in Ruby.

### The Definition (P3)

`@squish`, `Unit`, `squish.defaults`, `Handoff` overrides, and `Rescue` all build the same frozen
`squishling.Definition` dataclass with the fields of translation guide section 4. `squishling.layering.overlay(lower,
upper)` is the single implementation of F-LAYER. `Definition.to_json()` serializes deterministically (sorted keys,
callables excluded), for the conformance suite and fingerprint parity. Nothing in the runtime reads a decorator's
arguments directly.

## 3. Canonical example

The TicketTriager scenario (reference section 2). All snippets are illustrative.

**Stage A: zero code.** The body is the docstring, so every call goes to the LLM.

```python
# triage.py
from dataclasses import dataclass
from typing import Annotated, Literal

from squishling import Context, Meta, SquishlingError, Step, squish


@dataclass(frozen=True, slots=True)
class Triage:
    priority: Literal["low", "medium", "high"]
    team: str
    note: Annotated[str | None, Meta("Anything unusual, or null.")]


@squish(
    escalation=[Step("claude-haiku-4-5", attempts=2), "claude-sonnet-5-5"],
    params={"temperature": 0},
    max_total_output_tokens=25_000,
)
async def triage(ticket_text: str, customer_tier: Context[str]) -> Triage:
    """Assign a priority and a team to a support ticket."""


@triage.validate
def enterprise_never_low(
    result: Triage, *, customer_tier: str, **_: object
) -> str | None:
    if customer_tier == "enterprise" and result.priority == "low":
        return "enterprise tickets are never low"
    return None


@triage.fallback
def safe_default(error: SquishlingError, **_: object) -> Triage:
    return Triage(priority="medium", team="support", note=None)


async def demo() -> None:
    r = await triage(ticket_text="Checkout is down", customer_tier="enterprise")
    assert r.priority == "high"  # a str from the Literal
    d = await triage.detailed(
        ticket_text="Checkout is down", customer_tier="enterprise"
    )
    assert (d.value.priority, d.squished) == ("high", True)
```

**Stage B: hardened.** The diff is purely additive: no existing line changes, and callers are untouched.

```diff
+import re
 from dataclasses import dataclass
 from typing import Annotated, Literal

 from squishling import Context, Meta, SquishlingError, Step, squish

+ROUTINE = re.compile(r"password reset|invoice copy", re.IGNORECASE)
+

 @dataclass(frozen=True, slots=True)
 class Triage:
     ...

 @squish(
     escalation=[Step("claude-haiku-4-5", attempts=2), "claude-sonnet-5-5"],
     ...
 )
 async def triage(ticket_text: str, customer_tier: Context[str]) -> Triage:
     """Assign a priority and a team to a support ticket."""
+    # Routine tickets are answered in Python, with no model call.
+    return Triage(priority="low", team="support", note=None)
+
+
+@triage.when
+def not_routine(ticket_text: str) -> bool:
+    return not ROUTINE.search(ticket_text)
```

`when` receives only the keywords it declares (here just `ticket_text`), evaluated before the body (F-ROUTE-01). A
`True` result sends the call to the LLM. Otherwise the body runs, and its return is validated and typed like LLM output
(INV-04). `triage(...)` returns a `Triage` either way.

**Handoff: Python first, LLM when the parser gives up.** `handoff` is the first parameter. It is hidden from the
signature callers see and from the wire (F-ROUTE-03).

```python
@dataclass(frozen=True, slots=True)
class Invoice:
    invoice_number: str
    total: float


@squish(model="claude-sonnet-5-5")
async def parse_invoice(
    handoff: Handoff[Invoice], vendor: str, document: str
) -> Invoice:
    """Extract the invoice number and total from a vendor document."""
    try:
        parsed = VendorFormats.fetch(vendor).parse(document)
    except VendorParseError as e:
        return await handoff(
            append_to_purpose="The parser failed; the error is in the context.",
            context={"parse_error": e},
        )
    return Invoice(invoice_number=parsed.number, total=parsed.total)
```

The declarative equivalent hands off only the parse failure and keeps the body free of `try` (F-ROUTE-04):

```python
@squish(
    model="claude-sonnet-5-5",
    rescue=[
        Rescue(
            VendorParseError,
            as_="parse_error",
            append_to_purpose="The parser failed; the error is in the context.",
        )
    ],
)
async def parse_invoice(vendor: str, document: str) -> Invoice:
    """Extract the invoice number and total from a vendor document."""
    parsed = VendorFormats.fetch(vendor).parse(document)
    return Invoice(invoice_number=parsed.number, total=parsed.total)
```

The class form of the same unit is in section 2. The Pydantic form of the result is in section 5.

## 4. Feature mapping table

Tier is the tier **in this implementation**. Where it differs from the reference, the note says why. "Reshaped" means the form
changes and the semantics are kept.

| ID | Python form | Tier | Notes |
|---|---|---|---|
| F-DECL-01 | `@squish(...)` on a typed function; `class X(Unit)` for shared policy | Core | Section 2. |
| F-DECL-02 | `purpose="..."` or `purpose=callable(**inputs)`; else the docstring | Core | `-OO` leaves no docstring: `ConfigurationError` at decoration. The callable gets keyword-filtered inputs (and `self` in a class). |
| F-DECL-03 | The return annotation; raw JSON Schema via `schema=JsonSchema({...})` | Core | A raw schema takes the F-SCHEMA-10 rules and yields a bare JSON value. |
| F-DECL-04 | `unit(...)` calls the function; a `Unit` method named `__call__` is the default entry | Core | Reshaped: the `Klass.call(...)` class shorthand is dropped, since Python has `Klass()(...)` and function units need none. |
| F-DECL-05 | Each `@squish` method of a `Unit` is an entry point; every per-method key is a `@squish(...)` keyword | Core (basic keys), Extended (rest) | A function unit has exactly one entry point. |
| F-DECL-06 | `Context[T]` parameter (function form); `context=("attr",)` (class form) | Core | Named members only (INV-16). |
| F-DECL-07 | `squish.defaults(...)`; `class X(Unit, **settings)` | Core (basic), Extended (rest) | Typed with `Unpack[ClassSettings]`. |
| F-DECL-08 | Class inheritance of `Unit`; `super()` is one call | Core | Override detection by unit-object identity (section 2). |
| F-DECL-09 | `append_to_purpose=("text", callable)`; `False` drops inherited | Extended | Added down the chain: defaults, subclass, method, handoff. |
| F-DECL-10 | `append_to_purpose=Source(obj)` read lazily with `inspect.getsource` | Extended | Reshaped: no parser (guide section 5). Resolved on the first call, cached, and a `ConfigurationError` if the source is unavailable (frozen app, `.pyc` only). Never at import. |
| F-DECL-11 | The body returns the result type or a `dict`; there is no `result()` builder | Core | Always re-validated and rebuilt (INV-04, section 5). |
| F-DECL-12 | None needed | Ruby-only | The decorator adds nothing to a user's namespace. The only clash is a `Unit` method shadowing an inherited non-`Unit` attribute, refused with `ConfigurationError` at class creation (INV-19). |
| F-ROUTE-01 | `@unit.when` or `when=`; a predicate of keyword-filtered raw inputs | Core | Evaluated before the body, on the raw (unsanitized) inputs. May be `async`. |
| F-ROUTE-02 | A body that is a docstring, `...`, `pass`, or a direct `raise NotImplementedError` | Core | Bytecode-shape check, no source needed (section 2). |
| F-ROUTE-03 | A first parameter annotated `Handoff[T]`, injected by the engine | Core | Section 6. |
| F-ROUTE-04 | `rescue=[Rescue(Err, as_="key", **overrides)]` | Extended | Reshaped: a keyword instead of a `.rescue` companion, because it carries no function. `as_` avoids the keyword `as`. |
| F-ROUTE-05 | A `ContextVar` frame stack | Core | Section 8. |
| F-ROUTE-06 | Every body return is serialized, validated, and rebuilt | Core | Hand-built dataclass, `dict`, `None`, Pydantic instance, or another type's result all go through the same check. |
| F-ROUTE-07 | `await unit.detailed(...)` returns `Squished[T]` with `.squished` | Core | P12. The plain call returns `T`. |
| F-ROUTE-08 | Shown in section 3: add a body, then `@unit.when`; callers never change | Core | A design goal, proven by the additive diff. |
| F-LAYER-01 | `model=` xor `escalation=` per level; the first level that sets one supplies it whole | Core | Both at once, or a list as `model=`, is a `ConfigurationError` at declaration. |
| F-LAYER-02 | `params=` dicts merge key by key and per step; `None` unsets | Core | Reserved keys refused (INV-18). |
| F-LAYER-03 | `Step(model, provider=...)`; `provider=` beside no model is refused | Extended | |
| F-LAYER-04 | `layering.overlay`: harness and cache replaced, budgets limit by limit (`False` lifts), `squawk` and `squawk_on` per key, sanitizers all run | Core / Extended | Same rules as Ruby. |
| F-LAYER-05 | The `Handoff.__call__` signature has no schema, `when`, `fallback`, `validate`, or `sanitize` parameter | Core | Enforced by the signature, so the type checker flags a violation. |
| F-LAYER-06 | Inheritance of every `Unit` declaration; `append_to_purpose` sections add up | Core | |
| F-MODEL-01 | `model="m"` (one attempt) or `escalation=[...]` | Core | No separate retry count (INV-06). |
| F-MODEL-02 | `Step.attempts` (default 1) | Core | |
| F-MODEL-03 | `Step.priority`; `order=` is not implemented | Extended | The deprecated alias is dropped: a new implementation has no legacy callers. |
| F-MODEL-04 | `Step.rotate` (default `True`); counts per unit label, guarded by a `threading.Lock` | Extended | Shared across threads, not processes. |
| F-MODEL-05 | `Step.include_when=callable(**inputs)` | Extended | An empty result raises `ConfigurationError`. |
| F-MODEL-06 | `Step.provider` | Extended | |
| F-MODEL-07 | `Step.adapter` (a registry name) | Extended | Unknown name: `ConfigurationError` when the call starts. |
| F-MODEL-08 | `Step.params` and unit-level `params=` | Core | |
| F-MODEL-09 | `Step.cache`: `"system"`, `True`, `False`, or `Cache(...)` | Extended | |
| F-MODEL-10 | `Step.forward_rejected` (default `True`) | Extended | The 4,000-character cap is an engine constant. |
| F-MODEL-11 | `Step.retry_temperature` | Extended | |
| F-MODEL-12 | Engine behavior: same-chat retries per step, fresh chat per new step, `repeated` and `RateLimitError` skip the rest | Core | Pure engine, identical wire messages. |
| F-MODEL-13 | `configure(default_model=...)` xor `default_escalation=`, then the adapter's default | Core | |
| F-HARN-01 | `Escalation()`; `harness="escalation"` | Core | The default. |
| F-HARN-02 | `Squishsum(compare=...)` | Extended | Two concurrent samples (section 8). |
| F-HARN-03 | `JudgedSquishsum(judge=Step(...), judge_instructions=...)` | Extended | The judge sees the full input (INV-09 notes). |
| F-HARN-04 | `Judgment(step, min_confidence=0.8)` as the judge | Extended | Needs an adapter with `judgments`. |
| F-HARN-05 | `compare=callable(a, b, **inputs)` | Extended | |
| F-HARN-06 | Subclass `squishling.Harness` and implement `async def run(self, run: Run)` | Extended | `Run` primitives are `async` methods; options are dataclass fields, validated in `__post_init__`. |
| F-HARN-07 | `register_harness(name, cls)`, lock-guarded; built-in names cannot be replaced | Extended | |
| F-HARN-08 | Engine rule: a harness raises only taxonomy errors | Core | A harness's return must be a result its `Run` produced (INV-23). |
| F-SCHEMA-01 | Return-type annotations (table in section 5) | Core | `tuple[A, B, *tuple[C, ...]]` is the typed tuple with a rest. |
| F-SCHEMA-02 | Strict derivation plus an independent strictness gate | Core | Refusals in section 5. |
| F-SCHEMA-03 | `X \| None` becomes `anyOf: [X, {"type": "null"}]`, key required | Core | A default value never makes it optional on the wire. |
| F-SCHEMA-04 | The user's own frozen dataclass, Pydantic model, or `TypedDict`; non-object types are bare values (wrapped on the wire, F-SCHEMA-13) | Core | Reshaped: no `[]`/`to_h`; use `squishling.to_data(result)`. A multi-branch union of objects is typed by its `type` discriminator (F-SCHEMA-12), not plain hashes. |
| F-SCHEMA-05 | Field names starting with `_` (or non-identifier wire names without `Meta(name=)`) are refused | Core (concept) | The Ruby list is **Ruby-only**. The result is the user's type, so nothing of ours can be shadowed. |
| F-SCHEMA-06 | Integral floats are accepted for `int` and rebuilt as `int`; `3.5` is rejected | Core | `jsonschema` Draft 2020-12 already treats `3.0` as an integer. The builder converts. |
| F-SCHEMA-07 | `Meta(description=...)`, or Pydantic `Field(description=...)` | Core | Sent as guidance, never enforced. |
| F-SCHEMA-08 | `@local_rules(...)` on the result type: `Given(...)`, `dependent_required=`, `dependent_schemas=` | Extended | Stripped from the wire schema, enforced locally (INV-05). |
| F-SCHEMA-09 | `Meta(pattern=...)`, ECMA-262 translated to `re` | Core | Section 5. |
| F-SCHEMA-10 | `schema=JsonSchema({...})` | Extended | Local `$ref`s only, aliases refused, `type: "object"` required. |
| F-SCHEMA-11 | Field `validate=` (see F-VALID-02) | Core | |
| F-SCHEMA-12 | Every branch of an object union declares `type: Literal["<branch>"]`; the implementation checks it (a missing field, a non-`Literal`, duplicate values) | Core | Python authors declare the property, so Ruby's plain-hash form and this one share one wire schema. A branch member whose wire name is `type` for another purpose is a `ConfigurationError` that says to rename it with `Meta(name=...)`. |
| F-SCHEMA-13 | A non-object root (`bool`, `str`, `list[X]`, a union) is wrapped by the engine as `{"value": …}` and unwrapped after validation | Core | The adapter always receives an object root. Error paths are relative to the declared schema. |
| F-VALID-01 | `@unit.validate` or `validate=`: `(result, **inputs) -> None \| str \| list[str] \| bool` | Core | `None`, `True`, `""`, `[]` accept. `False` is the generic rejection. Runs on schema-valid LLM output only. May be `async`. |
| F-VALID-02 | `Meta(validate=callable(value, **inputs))` on a top-level field | Core | Order: schema, field rules, then `@unit.validate`. A `description` attribute on the rule is appended to the field description. |
| F-VALID-03 | Message hygiene; the `source` is `"validator"` | Core | Messages must not interpolate the model's value. |
| F-VALID-04 | User callables raise through unwrapped | Core | |
| F-FAIL-01 | The `SquishlingError` hierarchy (section 8) | Core | Test errors sit outside it (INV-25). |
| F-FAIL-02 | Adapter retries, then the next attempt in a fresh chat, then `LLMError` | Core | |
| F-FAIL-03 | `RateLimitError` skips the step's remaining attempts; never sleeps; `.retry_after` | Core | |
| F-FAIL-04 | `ConfigurationError` from the adapter ends the call | Core | A media type the adapter does not take is refused before any request. |
| F-FAIL-05 | `RequestRejectedError` with `provider_status` and `provider_code` as plain tokens | Core | Overlong prompt is an `LLMError`. |
| F-FAIL-06 | `InvalidOutputError` after every attempt; a code-fenced JSON reply is accepted | Core | `json.loads` with `parse_constant` rejecting `NaN`/`Infinity` (Python accepts them by default). |
| F-FAIL-07 | `@unit.fallback` or `fallback=`: `(error, **inputs) -> T \| dict` | Core | Catches `InvalidOutputError` and `LLMError` only. No `Handoff` is in scope, so it cannot call it. |
| F-FAIL-08 | `max_total_output_tokens` and `max_total_input_tokens` | Core | Checked before each request against the call's tally. |
| F-FAIL-09 | Messages carry paths and positions only; at most 20 listed | Core | Pydantic errors are rebuilt from `loc` and `type`, never `input_value`. |
| F-FAIL-10 | `error_details`: tuple of `Detail(message, source, model_derived)` | Core | `source` is a `Literal["schema", "validator", "parse", "squishling"]`. |
| F-FAIL-11 | Adapters raise `from` a `ProviderFailure` only | Core | Also clears `__context__` (INV-27). `keep_cause=True` opts into the original. |
| F-FAIL-12 | `finish_reason: str \| None`; `.truncated` is a property | Core | |
| F-FAIL-13 | `DisagreementError.candidates` as typed results | Extended | |
| F-INPUT-01 | The signature binds the passed arguments to JSON | Core | Only passed arguments are sent, not defaults (wire parity). `*args` is refused. Section 9. |
| F-INPUT-02 | Normalize, sanitize, serialize in `Payload.build` on the caller's context | Core (normalize, serialize), Extended (sanitize) | One `InputRejectedError`. |
| F-INPUT-03 | `sanitize=callable(*, value, path, reject)`; also `config.sanitizer` | Extended | Parents first; keys never offered. |
| F-INPUT-04 | `Image`, `Document`, duck-typed file shapes | Extended | Reshaped: no URI type, so an image URL is `Image.from_url(url, media_type=)`. |
| F-INPUT-05 | `max_files`, `max_file_bytes`, `max_total_file_bytes` | Extended | |
| F-INPUT-06 | Arguments, `Context[...]`/`context=` names, handoff `context=`, `Source(...)` | Core | |
| F-OBS-01 | `squawk=callable(*, output, metadata, error)` | Core | Keyword-filtered. May be `async`. Exceptions propagate. |
| F-OBS-02 | `squawk_on=SquawkOn.REJECTIONS \| SquawkOn.FINAL` | Core | `enum.Flag`. Strings are accepted too. |
| F-OBS-03 | One final report for a stopped call | Core | |
| F-OBS-04 | UUID `call_id`; `with squishling.with_call_id(id) as h`; `call_id=` declaration | Core (generated), Extended (supplied) | A `ContextVar`. |
| F-OBS-05 | `OuterLoopAgent` protocol: `around(call)` is a context manager | Extended | Optional hooks by `getattr`. Section 10. |
| F-OBS-06 | `logging.getLogger("squishling")` with a `NullHandler` | Core | `config.logger` overrides. |
| F-OBS-07 | `Usage` frozen dataclass | Core | |
| F-APPR-01 | `apprentice=Apprentice(when=, compare=, key=, report=, report_baseline_output=, goal=)` | Extended | Reference semantics. |
| F-APPR-02 | `Outcome` `StrEnum` from `key=` | Extended | |
| F-APPR-03 | `runner="inline" \| "thread" \| "task" \| callable`; `drain()` and `adrain()` | Extended | `"task"` (an `asyncio` task) is Python's native addition. |
| F-APPR-04 | `squishling.record_outcome(chosen=, request_id= \| call_id=, apprentice=, person=)` | Extended | |
| F-EXP-01 | `unit.experiment(name, goal=, hypothesis=, window=, split_by=, challenger=Challenger(...))` | Extended | A plain call, declared once, frozen. Exactly one challenger. Never with `apprentice=`. |
| F-EXP-02 | `Assignment`: SHA-256 of key and unit into 10,000 buckets | Extended | Bucket hash and fingerprint digest are defined in the reference (F-EXP-02). Callables fingerprint by definition site, which is implementation-local. |
| F-EXP-03 | `Challenger(model=, escalation=, params=, harness=, purpose=, ..., arguments={name: fn}, output_overrides={field: Meta(...)}, revert_on=(...))` | Extended | `output_overrides` can change rules, never types. |
| F-EXP-04 | Revert on `InvalidOutputError`, `LLMError`, `revert_on`, or a refused transformed input | Extended | |
| F-EXP-05 | `Window(starts_at, ends_at)`, `experiment_ended`, `experiment_running`, `config.experiments_enabled` | Extended | |
| F-ADAPT-01 | `Adapter` `Protocol`: `complete(request) -> Response`, optional `acomplete`; frozen `Request` and `Response` | Core | Optional hooks by `getattr`. `capture_context` and `with_context` are unnecessary: `contextvars` are copied to worker threads. |
| F-ADAPT-02 | `Adapter` base helpers: `http_failure(status, retry_after=)`, `context_length(...)`, `fail(...)` | Core | Same status table. |
| F-ADAPT-03 | `register_adapter(name, factory)`; entry points group `squishling.adapters` | Core | Built-ins register through the same call. |
| F-ADAPT-04 | `adapter=["my_adapter", OpenAICompatible(...)]` candidates | Extended | First registered, importable, `available()` entry wins. |
| F-ADAPT-05 | `SQUISHLING_ADAPTER`, read at resolution | Extended | |
| F-ADAPT-06 | `squishling.Secret` | Core | Section 13 and INV-27. |
| F-ADAPT-07 | `OpenAICompatible` on `http.client` and `ssl`, in the core package | Core | The only provider adapter in the initial scope, built and maintained with the implementation. Section 13. |
| F-ADAPT-08 | Ecosystem adapter (a candidate: `squishling-litellm`, LiteLLM) | Extended | Later, optional, on demand, no commitment. Not in the initial scope. Section 13. |
| F-CONF-01 | `squishling.configure(**changes)` swaps a frozen `Config`; `config()` reads; `reset_config()`; `override(**changes)` is a scoped context manager | Core (basic), Extended (rest) | |
| F-CONF-02 | `apprentice_enabled` and `experiments_enabled` on `Config` | Extended | |
| F-TEST-01 | `squishling.testing.FakeAdapter` | Core | Section 11. |
| F-TEST-02 | `fake.on(...).fail("rate_limit", retry_after=30)` | Core | Intents as in the reference. |
| F-TEST-03 | `fake.requests`, `fake.conversations`, `fake.requests_for(...)` | Core | |
| F-TEST-04 | `fake.assert_llm_calls(n)`, `assert_no_llm_call()`, `forbid_provider_calls()` | Core | The pytest plugin makes the last an option. |
| F-TEST-05 | `testing.stub_result(unit, ...)`, `testing.stub_error(unit, Err)` | Core | Builds real, schema-validated results. |
| F-TEST-06 | `testing.validate`, `fallback_for`, `preview`, `valid_reply_for`, `invalid_reply_for` | Core | |
| F-TEST-07 | `fake.apprentice(...)`, `testing.with_challenger`, `with_champion`, `on(arm=)` | Extended | |
| F-VERIFY-01 | `squishling.verify()`, `squished_units()` | Core | Section 12. |
| F-VERIFY-02 | `python -m squishling verify`; pytest helper `assert_squishling_valid` | Core (the concept) | |
| F-CONC-01 | `ContextVar` routing state; callbacks run on the caller's task and context | Core (the rule), Extended (samples) | Section 8. |

## 5. Schema and typed results

### The result type is the schema

The return annotation is read once, at decoration, by `squishling.schema.derive` (an in-house walker over
`typing.get_type_hints`). It produces the strict JSON Schema that is sent and validated against. Three front ends feed
the same walker and produce the same schema:

| Result type | Status | Built from validated data by |
|---|---|---|
| `@dataclass` (frozen recommended) | Core, default | constructor on the converted fields |
| Pydantic v2 `BaseModel` (needs `squishling[pydantic]`) | Core | `Model.model_validate(data)`, errors rebuilt without input values |
| `TypedDict` (all keys required) | Extended | the converted `dict` |
| A bare type: `str`, `int`, `Literal[...]`, `list[Item]`, `X \| None`, `Enum` | Core | converted value |

`verify()` warns about a non-frozen dataclass (F-SCHEMA-04 calls for immutable records). The walker does not call
Pydantic's `model_json_schema()`: it reads `model_fields` (annotation, `description`, `alias`, and `annotated_types`
metadata such as `Ge` and `MinLen`) so that one derivation owns strictness and there is one schema shape across
front ends and across implementations.

```python
# The Pydantic form of the section 3 result.
class Triage(BaseModel):
    priority: Literal["low", "medium", "high"]
    team: str
    # Nullable, and still required on the wire.
    note: str | None = Field(description="Anything unusual, or null.")
```

### Derivation table

| Python | Strict JSON Schema |
|---|---|
| `str`, `int`, `float`, `bool` | `string`, `integer`, `number`, `boolean` |
| `X \| None`, `Optional[X]` | `{"anyOf": [<X>, {"type": "null"}]}`, and the key is in `required` |
| `Literal["a", "b"]`, `Enum`, `StrEnum` | `{"enum": [...]}` (an `Enum` result holds the member) |
| `list[X]`, `Sequence[X]` | `array` with `items` |
| `set[X]`, `frozenset[X]` | Refused in a result (use a list: the reference has no `uniqueItems`). Accepted as an input and sent as an array. |
| `tuple[A, B]`; `tuple[A, *tuple[C, ...]]`; `tuple[X, ...]` | `prefixItems` (with `items` for the rest), or `items` for `X, ...` |
| dataclass / `BaseModel` / `TypedDict` | `object`, every property in `required`, `additionalProperties: false` |
| `A \| B` of objects | `anyOf` of branches, each declaring `type: Literal["<branch>"]` (F-SCHEMA-12; values distinct) |
| `A \| B` of scalars (`int \| str`) | `anyOf`; at the root it is wrapped as `{"value": …}` (F-SCHEMA-13), as is any non-object root |
| `Annotated[T, Meta(...)]` or Pydantic `Field(...)` | `description`, `minLength`, `maxLength`, `pattern`, `minimum`, `maximum`, `exclusiveMinimum`, `exclusiveMaximum`, `multipleOf`, `minItems`, `maxItems` |
| a self-referential type | one `$defs` entry and `$ref: "#/$defs/Name"`; non-recursive types are inlined |
| `date`, `datetime`, `UUID` | `string` with `format` (Extended, built by the converter) |

Rules that follow from INV-01:

- **Defaults never reach the wire.** `note: str | None = None` is allowed so Python callers (and Stage B bodies) can omit
  it, but the schema still lists `note` as required and nullable. `default` and `default_factory` are not emitted.
- **Every property is required and extras are forbidden**, at the root, in nested objects, `items`, `prefixItems`,
  `$defs`, `anyOf` branches, and every `$ref` target. The strictness gate is a separate, in-house walker run on the
  *wire* schema (local-only keywords already stripped), so a derivation bug cannot ship a lax schema. It raises one
  `ConfigurationError` naming JSON paths, never values.
- **Refused with `ConfigurationError`, naming the field path:**
  - `dict[str, X]`, `Mapping`, `Any`, `object`, an unparametrized `list` or `dict` (a free-form object is not strict;
    use a list of pair-models);
  - a `TypedDict` with `total=False` or `NotRequired`, a Pydantic model with `extra="allow"` or with
    `computed_field`/`exclude=True` fields, a dataclass field with `init=False`;
  - an object-branch union where a branch lacks `type: Literal[...]`, whose `type` is not a one-value `Literal`, or whose values repeat (F-SCHEMA-12);
  - `Decimal`, `bytes`, `Callable`, and every other type not in the table;
  - `strict=False` anywhere (there is no such keyword, and a raw schema that is not strict is refused).
- **Wire names (P11).** The wire name is the field name (`snake_case`). The override is `Meta(name="priorityLevel")` or a
  Pydantic `alias`. A field named `class` or `from` needs the override, since they are Python keywords.
- **Enums.** A `Literal` is the lightest form. An `Enum` or `StrEnum` result field is rebuilt as the member.

### Local validation and the typed result

1. The reply is parsed (`json.loads`, with a code fence stripped, `NaN`/`Infinity` rejected, `RecursionError` mapped to a
   parse failure).
2. It is validated against the **local** schema (the wire schema plus the local-only keywords: `if/then/else`,
   `dependentRequired`, `dependentSchemas`). Section 13 explains the validator and the ECMA-262 `pattern` handling
   (INV-05).
3. It is built into the result type by the front end. Integral floats become `int` (F-SCHEMA-06).
4. Field `validate=` rules run, then `@unit.validate` (F-VALID-01/02).

**One result type from both paths (INV-04).** A hardened-path or fallback return takes steps 2 to 4 after being
*serialized to wire data* with `squishling.to_data` (a dataclass is walked by field, never by `vars`, so an extra
attribute set on an instance is not sent). A hand-built `Triage(priority="urgent", ...)` therefore fails the enum check
and raises `InvalidOutputError`, and a returned `dict`, `None`, or another type's result is checked the same way. The
value the caller receives is always rebuilt from the validated data, never the instance the body returned.

### Result metadata (P12)

`triage(...)` returns `T`. `triage.detailed(...)` is the sibling entry point with identical routing:

```python
@dataclass(frozen=True, slots=True)
class Squished(Generic[T]):
    value: T
    # True only when the LLM produced the value (F-ROUTE-07).
    squished: bool
    call_id: str
    # The request whose output was accepted; None on a hardened-path or fallback return.
    request_id: str | None
    model: str | None
    usage: Usage | None
```

A fallback return has `squished=False`.

## 6. Routing and handoff

Routing order for one call, all of it on the caller's context:

1. A stub from `squishling.testing`, if one is installed (tests only).
2. `@unit.when` is evaluated with the raw inputs. `True` sends the call to the LLM.
3. No predicate, or `False`: the body runs, unless it is a stub body (section 2), in which case the call goes to the LLM.
4. The body may hand off. A raise from the body is a `rescue` candidate (F-ROUTE-04) or propagates.
5. LLM output is parsed, validated, and built; the escalation, retry, budget, and fallback rules apply.

```python
@triage.when
def not_routine(ticket_text: str, **_: object) -> bool: ...


@parse_invoice.when
async def known_vendor(vendor: str) -> bool: ...  # async predicates are awaited
```

- **Predicate (F-ROUTE-01).** `@unit.when` registers the function and returns it unchanged. Registering twice is a
  `ConfigurationError`. Parameter names must be a subset of the unit's inputs unless the predicate takes `**kwargs`;
  `verify()` checks it by signature.
- **No implementation (F-ROUTE-02).** The bytecode-shape test of section 2. A unit with a stub body and a `when` that
  returns `False` still goes to the LLM, since there is nothing else to run.
- **Handoff (F-ROUTE-03).** The first parameter, annotated `Handoff[T]` (after `self` in a class), is injected. The type
  checker sees the unit as `Callable[P, Awaitable[T]]` with the handoff parameter removed, using a `Concatenate`
  overload of `squish`. The handoff is a frozen object bound to the call's frame:
  - `await handoff(*, purpose=None, append_to_purpose=None, context=None, model=None, escalation=None, provider=None,
    params=None, cache=None, harness=None, max_total_output_tokens=None, max_total_input_tokens=None) -> T` returns the
    typed result. The signature has no schema, `when`, `fallback`, `validate`, or `sanitize` parameter, so F-LAYER-05 is a
    type error.
  - It may be passed to helpers and used anywhere while the body is running. After the body returns, or from a
    fallback, `when`, or validator, it raises `SquishlingError`.
  - A handoff result is `squished=True`. The body may return it, or post-process it (it is already typed `T`, and the
    body's return is validated again).
  - In a `def` (sync) unit the same object is called without `await` and blocks.
- **Rescue (F-ROUTE-04).** `rescue=[Rescue(ErrType, as_="error", **handoff_overrides)]` is `handoff` from an
  `except`. Only ordinary `Exception` subclasses are accepted. `SquishlingError` subclasses, `NotImplementedError`, and
  `BaseException`-only classes (`CancelledError`, `KeyboardInterrupt`) are refused at declaration, so cancellation
  never turns into a model call. The first match wins, and a subclass's declarations precede its parent's. Rescue
  applies only while the body runs, so an error from `when`, the LLM path, or the fallback is never rescued.
- **Inner calls (F-ROUTE-05).** A call to the same unit made from its own `when`, `fallback`, or a purpose callable
  runs the body only. A call from within the body is routed on its own. `super()` in a `Unit` subclass is one call.

## 7. Escalation, harness, params and cache

`Step` is a frozen dataclass, and a bare string is its shorthand.

```python
@dataclass(frozen=True, slots=True)
class Step:
    model: str
    _: KW_ONLY
    attempts: int = 1
    # Give every step one, or none; ties form a tier.
    priority: int | None = None
    rotate: bool = True
    include_when: Callable[..., bool] | None = None
    provider: str | None = None
    adapter: str | None = None
    params: Mapping[str, Any] = field(default_factory=dict)
    cache: Cache | str | bool | None = None
    forward_rejected: bool = True
    retry_temperature: float | None = None
```

```python
@squish(
    escalation=[
        Step("claude-haiku-4-5", attempts=2, params={"temperature": 0}),
        Step("claude-sonnet-5-5", forward_rejected=False, cache=Cache(scope="system")),
    ],
    harness=JudgedSquishsum(
        compare=lambda a, b, **_: a.team == b.team,
        judge=Step("claude-sonnet-5-5"),
        judge_instructions="Prefer the safer team.",
    ),
    cache="system",
    squawk_on=SquawkOn.REJECTIONS | SquawkOn.FINAL,
    max_total_output_tokens=25_000,
    max_total_input_tokens=200_000,
)
async def triage(ticket_text: str) -> Triage: ...
```

- **One declaration of attempts (INV-06).** A level has `model=` or `escalation=`, never both, and levels are replaced,
  never merged. A `Step` has no retry count apart from `attempts`.
- **Priority and rotation (F-MODEL-03/04).** Steps tied on priority form a tier. The first model of a tier rotates per
  call, counted per unit label under a `threading.Lock`, and the tier's other models follow before the next priority.
  `rotate=False` pins the order. The count is taken once, at the start of the call, so a cancelled call cannot leave
  it inconsistent.
- **`include_when` (F-MODEL-05)** is applied before rotation and receives keyword-filtered inputs. It may be `async`.
- **Params (F-LAYER-02).** Dicts merge by key. A `None` value unsets an inherited key. `Params.RESERVED` (model,
  messages, structured-output format, tools, stream, `cache_control`) is refused at declaration (INV-18).
- **Cache (INV-17).** The default is `"system"`: the cache point ends the system prompt, so a call's own data is never
  written to the cache. `True` (request-wide) is opt-in. `Cache.scope` is Squishling's own key and never reaches a
  provider. An adapter with no caching ignores it.
- **Harness.** `Escalation()` (default), `Squishsum(compare=None)`, `JudgedSquishsum(compare=, judge=, judge_instructions=)`,
  and `Judgment(step, min_confidence=0.8)`. A string (`"squishsum"`) is the shorthand for defaults and for a registered
  custom name. Options validate in the dataclass's `__post_init__`, so a bad option is a `ConfigurationError` at import.
  A custom harness subclasses `Harness` and uses `Run` primitives (`inputs`, `label`, `steps`, `stages`, `stage`,
  `escalate`, `samples`, `judge`, `agree`, `log`), which are `async` methods valid only on the call's own context
  (INV-21). Its return must be a result its `Run` produced.
- **Budgets (INV-07).** Counted on the call's tally under a lock, checked before each request. A request in flight is
  never cut short, so a call can end above the limit by one request. Cache reads count only with
  `budget_counts_cache_reads=True`. The error is `BudgetExhaustedError`, an `InvalidOutputError`, so `fallback` and the
  one-rescue-path rule hold.

## 8. Errors and async/cancellation

### The hierarchy (F-FAIL-01, INV-08)

```
SquishlingError(Exception)
├── ConfigurationError                  setup mistake; never retried, escalated, or given to a fallback
│   ├── RequestRejectedError            provider_status, provider_code
│   ├── VerificationError               report, problems
│   └── MissingDependencyError          the adapter's package is not installed
├── InputRejectedError                  rejections: tuple[Rejection(path, message)]
├── InvalidOutputError                  errors, error_details, raw, attempts, models, finish_reason, .truncated
│   ├── DisagreementError               candidates, verdict, reason
│   └── BudgetExhaustedError            limit, max, used
└── LLMError
    └── RateLimitError                  retry_after: float | None
```

`squishling.testing` errors (`UnscriptedRequestError`, `ProviderCallError`, `SetupError`) subclass plain `Exception`.
Exceptions are the only error channel. No `Result` type is added, since `detailed()` already carries the success facts.
Exception messages and `repr` never include the response (INV-09). `InvalidOutputError.raw` is the opt-in channel and is an
attribute only, never in `args`, `str`, or `repr`. A `__reduce__` keeps it picklable for `multiprocessing` and task
queues.

User code is never wrapped. `BaseException`s that are not `Exception`s (`asyncio.CancelledError`, `KeyboardInterrupt`,
`SystemExit`) propagate untouched through every layer: the fallback, rescue, and retry code all catch narrow classes.

### Async-first, with a sync twin that needs no event loop

The decorator preserves the function's color, like `functools.wraps`:

| Declaration | `unit(...)` | Twin |
|---|---|---|
| `async def` | returns a coroutine | `unit.sync(...)` blocks (and `unit.sync.detailed(...)`) |
| `def` | blocks | `await unit.aio(...)` (and `unit.aio.detailed(...)`) |

The whole engine (`Run`, harnesses, retries) is written **once, as `async` code**. A `Transport` object supplies the
only two effects that differ:

- `async send(request)`: one provider request. The async transport calls `adapter.acomplete` if the adapter has it.
  Otherwise it runs the blocking `adapter.complete` through `asyncio.to_thread`, which copies the context.
  The sync transport calls `adapter.complete` directly.
- `async send_many(requests)`: the two samples of a squishsum. The async transport uses tasks (the first failure cancels
  the sibling and is raised **unwrapped**, never an `ExceptionGroup`). The sync transport uses a
  `ThreadPoolExecutor` with `contextvars.copy_context().run`.

The sync twin is driven by hand, with no `asyncio.run` and no loop:

```python
from collections.abc import Coroutine
from typing import Any, TypeVar, cast

T = TypeVar("T")


def drive(coro: Coroutine[Any, Any, T]) -> T:
    try:
        while True:
            yielded = coro.send(None)
            if yielded is not None:  # it awaited a real event-loop future
                coro.close()
                raise ConfigurationError(
                    "a blocking call awaited the event loop; use the async entry point"
                )
    except StopIteration as stop:
        return cast("T", stop.value)
```

An `async def` callback that never truly suspends (the common case) runs fine under `drive`. One that does suspend
raises that `ConfigurationError`, and the message tells the caller to use the async entry point. An async-only adapter
(`acomplete` without `complete`) is refused the same way. This keeps `asyncio` out of the sync path, so it works in
scripts, Celery tasks, and Django's sync views. A `def` unit's `handoff(...)` is blocking, and a `def` unit used through
`.aio` runs its body on the loop thread, as any sync function called from async code does.

### Context and callbacks (INV-21, F-CONC-01)

- **Routing state is a `ContextVar`.** The frame stack (the current unit, receiver, and phase), the `with_call_id`
  handle, and the testing overrides all flow across `await`, and are copied into tasks and `to_thread` workers.
- **Callbacks run on the caller's context.** `when`, `validate`, `fallback`, `compare`, `include_when`, sanitizers,
  `squawk`, and purpose callables are called by the engine coroutine, so they run on the caller's task or thread with its
  context. Only `adapter.complete` ever runs on a worker, which is exactly "only provider requests run on workers."
  `Run` primitives check that they are called from the owning context and raise `ConfigurationError` otherwise.
- **Shared state is locked.** Rotation counts, the registries, `Config` swaps, and the budget tally use
  `threading.Lock`. The implementation does not rely on the GIL, so free-threaded CPython behaves the same.
- **Apprentice jobs** copy the context at submission. A `"thread"` runner runs the whole `Run` on its thread, and a
  `"task"` runner runs it as a task.

### Cancellation and timeouts

- A caller cancels with the standard tools: `task.cancel()`, `asyncio.timeout()`, or `asyncio.wait_for`. The engine
  never swallows `CancelledError`.
- The stdlib adapter's blocking read cannot be interrupted by `to_thread`. It checks a `threading.Event` between 1 s
  socket reads, which the async transport sets on cancellation, so a cancelled call's thread ends within about a
  second. `total_timeout` bounds it regardless. The adapter keeps no connection pool: each request opens its own
  connection, so there is nothing to leak on cancellation, at the cost of a TLS handshake per request. A natively
  cancellable, pooled transport is not in the initial scope (section 13, Later).
- Cancellation leaves no shared state inconsistent. The budget tally belongs to the call's `Run`, which is dropped. The
  rotation count was taken at the start. A sibling sample is cancelled with its call. No report is made for a cancelled
  call (`squawk` fires after completed attempts only), and a request that finished is already in the tally.
- Sync callers use the adapter's `total_timeout` and `KeyboardInterrupt`.

## 9. Inputs and files

The signature binds the passed arguments (`inspect.signature(fn).bind`, **without applying defaults**: the wire carries
"the values passed to this operation"). Parameters are mapped by their declared names. Parameters annotated
`Context[T]` go under `"context"`, and `Handoff` is dropped. `*args` is refused at decoration (it has no wire name).

**One pipeline (INV-14), built on the caller's context** by `Payload.build`:

1. **Normalize.** Plain data passes: JSON primitives, `Enum` (its value), `datetime`/`date`/`time` (ISO 8601), `UUID`,
   `list`/`tuple`, `dict` with `str` keys, `set`/`frozenset` (as a list), dataclasses (walked by field), `NamedTuple`,
   `TypedDict`, Pydantic models (declared fields only), exceptions (class and message), `Image`, and `Document`. Any other
   object raises `ConfigurationError` naming its class, **unless it defines `__squishling__(self)`**, which returns
   plain data and wins over everything except `str`, `Image`, and `Document`. This is the INV-16 gate: an ORM model,
   an open session, or a client object is never serialized by accident. A walker with an explicit stack refuses an input
   nested about 100 levels deep (`InputRejectedError`, not `RecursionError`).
2. **Sanitize.** Each sanitizer runs a full pass, in order: `config.sanitizer`, then each class in the chain, then the
   unit. It is `callable(*, value, path, reject)`, offered every data node (never a key) parents first. `reject("why")`
   records a refusal and the pass continues, and the return value replaces the node.
3. **Serialize.** Files become `{"attached_image": N}` and `{"attached_document": N}` placeholders (numbered per kind,
   deduplicated by content). A file no adapter takes (`adapter.media_types(step)`), or one over a limit, is refused.

Every refusal is one `InputRejectedError` listing each problem by path. Only an identifier-shaped `str` key is quoted, and
other keys are masked as `[key]`. It carries no values, bytes, file names, or URLs. The hardened path, `when`, and `fallback`
receive the inputs as passed. The `squawk` `input`, judges, and escalation use the sanitized payload.

```python
import re
from collections.abc import Callable

EMAIL = re.compile(r"[\w.+-]+@[\w-]+\.[\w.]+")


def redact_email(*, value: object, path: str, reject: Callable[[str], None]) -> object:
    return EMAIL.sub("[email]", value) if isinstance(value, str) else value


@squish(model="claude-sonnet-5-5", sanitize=redact_email)
async def summarize(body: str, screenshot: Image | None = None) -> Summary:
    """Summarize the message."""
```

**Files (F-INPUT-04/05).** `Image` and `Document` have `from_path`, `from_bytes`, `from_url(url, media_type=)`. The
duck-typed shapes are `pathlib.Path`, binary `IO` objects, `bytes` with a known signature, Starlette's `UploadFile`, and
Django's `UploadedFile` and `FieldFile`. A `str` is never read as a file, and Squishling never downloads an image URL.
`Image`/`Document` keep their bytes in a private slot. `repr`, `str`, `__reduce__` (pickle), `copy`, and `dataclasses`
helpers either omit the bytes or refuse (INV-15). `max_files` (20), `max_file_bytes` (20 MB), and `max_total_file_bytes`
(100 MB) are checked before reading where the size is known, and a stream is read at most one byte past its limit.

## 10. Observability

- **`squawk`** is a callable `(*, output, metadata, error)` receiving only the keywords it declares, sync or `async`,
  run inline on the caller's context after every attempt. `squawk_on` is a `SquawkOn` flag (`ALL`, `REJECTIONS`,
  `RETRIES`, `FINAL`, combined with `|`), resolved separately from the hook. `metadata` carries the reference's keys,
  including `input` (sanitized), `usage`, `call_id`, and the experiment and apprentice tags. A stopped call (budget
  or disagreement) sends exactly one final report with no output (INV-13), once even when it passes through an outer call.

```python
import logging
from collections.abc import Mapping
from typing import Any

log = logging.getLogger(__name__)


def audit(
    *, output: object, metadata: Mapping[str, Any], error: Exception | None
) -> None:
    extra = {"label": metadata["label"], "attempt": metadata["attempt"]}
    log.info("attempt", extra=extra | {"ok": error is None})
    if output is not None:
        store(metadata["call_id"], output)  # the app's own opt-in disclosure
```

- **Outer-loop agent (INV-22).** A `Protocol` with `around(call) -> ContextManager[Scope]`, where `Scope.usage` is set
  by the engine, plus optional hooks the engine calls only when the agent defines them (`report`, `invalid_output`,
  `apprentice`, `outcome`, `experiment`, `experiment_ended`, `experiment_running`). `Call` and `Usage` carry metadata and
  counts, never input or output. An agent's own exceptions propagate, except `experiment` while a call is failing and
  `experiment_ended`, which are logged by class. With `outer_loop_agent=None`, an installed `squishling-coolhand` is
  detected by entry point, and it never breaks a call it cannot declare (it is failsafe, per the reference).
- **Logging.** The core uses `logging.getLogger("squishling")` and installs a `NullHandler`. It logs at DEBUG when a
  call routes to the LLM, at WARNING on escalation and fallback, and always by label, attempt, and error class.
  `extra=` fields are the same safe metadata and never the response. `Config.logger` overrides the logger.
- **OpenTelemetry** is `squishling-otel`, an outer-loop agent that opens one span per provider request with the GenAI
  semantic-convention attributes (`gen_ai.request.model`, `gen_ai.usage.input_tokens`, `gen_ai.usage.output_tokens`), the
  `call_id`, and the attempt. It records no prompt, input, or output. Content capture is the app's own `squawk`.
- **Call ids (INV-12).** `call_id` is a UUID, and each request is `f"{call_id}.{n}"` (`n` from 1, counted in start order
  under a lock). `with squishling.with_call_id("order-123") as handle:` supplies one (claimed by the first call in the block,
  validated up front), and `handle.accepted_request_id` names the accepted request. They never reach the provider.

## 11. Testing

**The fake is a real adapter (INV-25).** `squishling.testing.FakeAdapter` implements the `Adapter` protocol. No mocking
library and no test framework is imported. `squishling.testing` is never imported by `squishling/__init__`.

```python
from triage import triage

from squishling.testing import FakeAdapter

LOW = {"priority": "low", "team": "api", "note": None}
HIGH = {"priority": "high", "team": "api", "note": None}


async def test_enterprise_low_is_retried() -> None:
    fake = FakeAdapter()
    fake.on(model="claude-haiku-4-5", attempt=1).reply(LOW)
    fake.on(model="claude-haiku-4-5", attempt=2).fail("rate_limit", retry_after=30)
    fake.on(model="claude-sonnet-5-5").reply(HIGH)

    # A ContextVar override, so it is safe under asyncio and pytest-xdist.
    with fake.installed():
        r = await triage(ticket_text="API is down", customer_tier="enterprise")

    assert r.priority == "high"
    assert [q.model for q in fake.requests] == [
        "claude-haiku-4-5",
        "claude-haiku-4-5",
        "claude-sonnet-5-5",
    ]
    assert fake.requests[1].errors == ["enterprise tickets are never low"]
```

- **Script (F-TEST-01/02).** `fake.on(step=, model=, provider=, adapter=, attempt=, sample=, role=, apprentice=, arm=)`
  selects a rule. `.reply(value)` takes a `dict`, `str`, `None`, an exception, or a `Reply(content, model=, usage=)`. `.fail(intent)`
  takes `"server_error" | "overloaded" | "timeout" | "context_length"` (an `LLMError`), `"rate_limit"` (a
  `RateLimitError`), or `"bad_request" | "unauthorized" | "forbidden"` (a `ConfigurationError`). An unscripted request
  raises `UnscriptedRequestError`, not a `SquishlingError`, so a fallback cannot hide it.
- **Inspection (F-TEST-03).** `fake.requests` (arguments, context, images, system prompt, schema, step, role, sample,
  attempt, conversation, errors, forwarded output), `fake.conversations`, and `fake.requests_for(...)`.
- **Guards (F-TEST-04).** `fake.assert_llm_calls(n)`, `fake.assert_no_llm_call()`, and `forbid_provider_calls()` (a session
  guard that makes any real adapter's `complete` raise `ProviderCallError`).
- **Stand-ins for callers (F-TEST-05).** `testing.stub_result(triage, priority="high", team="api", note=None)` builds a real,
  schema-validated result. `with testing.stub(triage, result): ...` and `testing.stub_error(triage, LLMError)` replace a unit for code
  that calls it, through the same context-variable override (no `unittest.mock`).
- **Offline helpers (F-TEST-06).** `validate(triage, value)`, `fallback_for(triage, error)`, `preview(triage, **inputs)` (the system
  prompt, user message JSON, and schema, with no request), `valid_reply_for`, and `invalid_reply_for`.
- **pytest plugin (`squishling-pytest`, optional).** Registered by the `pytest11` entry point. It provides the
  `fake_squishling` fixture (a `FakeAdapter` installed for the test and reset after it, with `Testing.reset!`
  semantics), the `--squishling-forbid-provider-calls` option, and the `@pytest.mark.squishling_offline` marker. Because it only wraps
  `squishling.testing`, unittest and other runners lose nothing.
- **Conformance.** `python -m squishling.conformance <dir>` loads the shared JSON fixtures (guide section 8), builds each
  `Definition` with `Definition.from_json`, installs a `FakeAdapter` from the script, and diffs `expect`, including the exact
  system prompt, user JSON, and strict schema.

## 12. Verification

`squishling.verify()` makes no request and calls none of the user's code (INV-20): no body, `when`, validator, or adapter
`complete`. It builds each schema, checks strictness, `pattern` syntax, `$ref`s, reserved params, escalation and
provider pairing, callback signatures against the unit's inputs (by `inspect.signature` only), harness registration,
`call_id` declarations, experiment-versus-apprentice exclusivity, and that the default adapter resolves (building an adapter
and asking `available()`, never through `Testing`'s override). It returns a `Report` with `.ok`, `.problems`,
`.warnings`, and `raise_for_problems()` (which raises `VerificationError`).

```python
import squishling

report = squishling.verify()
report.raise_for_problems()  # or: assert_squishling_valid() in a pytest test
```

Units are recorded in a registry of weak references (`weakref.WeakSet`, lock-guarded), so reloaded modules can be
collected. `squished_units()` lists the live ones.

**CLI.** `python -m squishling verify [--module pkg.units ...] [--format text|json]` imports the named modules (module-level
decoration is the only user code that runs; no unit is called) and exits `1` on problems. It fits `pre-commit` and CI.
`python -m squishling preview pkg.units:triage --input '{"ticket_text": "..."}'` prints the prompt and schema.

**Type-checker friendliness.** The package ships `py.typed`. `squish` is overloaded on `ParamSpec`, so the unit keeps the
function's parameters and its return type, and a `Handoff[T]` first parameter is removed from the callable the caller sees
(`Concatenate`). `Squished[T]` is generic, so `.detailed()` is typed. The body is checked as ordinary code: a Stage B body
that returns a wrong type is a static error. Two caveats:

- `mypy` reports `[empty-body]` for a docstring-only or `...` body with a non-`None` return. The documented setting is
  `disable_error_code = ["empty-body"]` for modules of units, or a per-line ignore. `pyright` treats these bodies as stubs.
- Callbacks (`when`, `validate`, `fallback`) are typed `Callable[..., X]`, because Python has no way to say "a subset of
  `P`'s keywords". `verify()` checks the names at runtime, and the result parameter is typed as `T`.

## 13. Packaging and ecosystem

### Dependency budget

| Package | Required? | Why | Alternative considered | Invariant or benefit |
|---|---|---|---|---|
| **Python 3.11+ standard library** (`dataclasses`, `typing`, `json`, `http.client`, `ssl`, `asyncio`, `contextvars`, `threading`, `logging`, `inspect`, `dis`, `re`, `hashlib`, `uuid`, `enum`) | Required | HTTP, JSON, async, regex, context-local state | httpx, orjson, anyio, structlog | INV-02, INV-26: no HTTP client and no provider SDK in core |
| **`jsonschema>=4.18,<5`** (brings `attrs`, `referencing`, `rpds-py`, `jsonschema-specifications`) | **Required** | Local Draft 2020-12 validation: `prefixItems`, `anyOf`, `$ref`, `if/then/else`, `dependentRequired`, `dependentSchemas`. Extended with a custom `pattern` keyword (below). The empty `referencing.Registry` retrieves nothing, so no `$ref` is ever fetched | In-house validator (a hand-rolled validator is a larger risk than the dependency, guide section 7); `fastjsonschema` (Draft 7 only, generates code with `exec`); `pydantic-core` (validates types, not JSON Schema; cannot express the local-only keywords or raw schemas) | INV-05 (local validation), INV-01 (strict check on a real validator's result), F-SCHEMA-10 |
| `pydantic>=2.7,<3` via **`squishling[pydantic]`** | Optional | A first-class result and input front end | Required (below) | Familiarity and FastAPI interop; read through `model_fields` |
| `squishling-otel` (`opentelemetry-api`) | Optional | Spans as an outer-loop agent | In core | Observability without INV-22 risk |
| `squishling-pytest` (`pytest>=8`) | Optional | `fake_squishling` fixture, options, marker | In core | INV-25 (core stays framework-free) |
| `squishling-fastapi` (`fastapi`) | Optional | Lifespan (`verify()` on startup, `adrain()` on shutdown), error-to-HTTP handlers, upload normalization | Docs only | Ecosystem fit |
| `squishling-django` | Optional | `AppConfig.ready()` verify, `SQUISHLING` settings, `UploadedFile` normalization | Docs only | Ecosystem fit |
| `squishling-coolhand` | Optional | The Coolhand outer-loop agent | In core | Isolation of a vendor SDK |
| Build and dev: `hatchling`, and the `dev` group (`pytest`, `mypy`, `pyright`, `ruff`, and the rest of Tooling and style, below) | Never in the wheel | Build and quality gates | | INV-26 |

### Supported adapters

**The initial scope is exactly one provider adapter: the native OpenAI-compatible one (F-ADAPT-07).** It is built and
maintained with the implementation, in the core package, on the standard library, so nothing else is needed to use
Squishling end to end. Ecosystem adapters are not in the initial scope.

| Adapter | Where | Status |
|---|---|---|
| **OpenAI-compatible** (F-ADAPT-07) | Core package, `http.client` and `ssl` | Initial scope. Reaches OpenAI, Ollama, vLLM, LM Studio, Together, Groq, and any server that speaks Chat Completions |
| **Scripted test adapter** (`FakeAdapter`, F-TEST-01) | The test support (`squishling.testing`, with `squishling-pytest` for the fixture) | Initial scope. A real adapter (INV-25), not a provider adapter |
| **Your own** | Yours | One `complete` method, plus `register_adapter` (F-ADAPT-03) |
| **LiteLLM** (`squishling-litellm`) | A separate, optional package | Later, Extended (F-ADAPT-08). On demand, no commitment |
| **httpx transport** (`squishling-httpx`, `httpx>=0.27`) | A separate, optional package | Later, Extended. Just another adapter (pooling, HTTP/2, native cancellation, proxy environment). On demand, no commitment |

**Later (not in the initial scope).** `squishling-litellm` and `squishling-httpx` are candidates only. Neither is
shipped or planned for the first release, and either would be an optional package that changes nothing in core. The
other optional packages above (Pydantic, OpenTelemetry, pytest, FastAPI, Django, Coolhand) are not adapters.

**Core must not need a provider SDK or an HTTP client library.** `OpenAICompatible` is in core, on `http.client` and `ssl`:

- It refuses plain `http` to a non-loopback host (`ipaddress` check on `127.0.0.0/8`, `::1`, `localhost`) unless
  `allow_insecure_http=True`. It verifies TLS with `ssl.create_default_context()`.
- It uses `http.client`, not `urllib.request`, because `urllib` follows redirects (replaying credentials) and reads proxy
  environment variables. A 3xx is a `ConfigurationError` (F-ADAPT-02). It does not read proxy environment variables, and it has no
  connection pool or HTTP/2. These are stated limits of the initial adapter.
- It sends `Accept-Encoding: identity` and refuses any `Content-Encoding`. It reads in chunks up to `max_response_bytes`
  and a `total_timeout` deadline. A failure status is classified by status even when its body is compressed or over the cap
  (the body is dropped unread). A limit error is a non-retried `LLMError` naming the limit, never the URL or body.
- Its credentials live in a `Secret` (below).

**`Secret` (F-ADAPT-06, INV-27).** A `__slots__` class that holds the value and exposes it only through `reveal()`. `__repr__`,
`__str__`, and `__format__` give `Secret(****)`. `__reduce__`, `__getstate__`, `__copy__`, and `__deepcopy__` raise
`TypeError`, so `pickle`, `copy`, and `dataclasses.asdict` cannot copy it. It is not a `str`, so `json.dumps` raises. Adapters keep keys and
key-bearing headers only in `Secret`s, with `field(repr=False)` on any dataclass that holds one.

### Pydantic: required or optional?

**Recommendation: optional (`squishling[pydantic]`), first-class, and the README shows both forms.** The walker is in
core either way, because strictness (INV-01), wire parity across implementations, and the typed builder must not depend on a
library whose `model_json_schema()` output is lax (defaults are not required, no `additionalProperties`) and whose
`ValidationError` text embeds the input value (an INV-09 hazard that we handle by rebuilding messages from `loc` and `type`).
Pydantic would replace only the dataclass-introspection half of the walker, and it would add a compiled wheel and four
packages to every install, including those of the many users who want a dataclass. Keeping it an extra costs one
extra front end to test (reading `model_fields`, building with `model_validate`) and loses nothing for Pydantic users.

### The validator and ECMA-262 `pattern` (INV-05)

`jsonschema` is required. Python's `re` is **not** ECMA-262: `$` also matches before a trailing newline, `\d` and `\w` are
Unicode, `.` excludes only `\n`, and the syntax differs. So `pattern` is handled in two steps, and the wire schema keeps the
ECMA string as written:

1. `Schema.Patterns` (at schema build, for every `pattern` and `patternProperties` key outside `enum`, `const`, `default`,
   and `$comment`) runs `squishling._ecma.translate`, an allow-list translator from ECMA-262 (`u` mode) to a `re` program:
   `$` becomes `\Z`, `\d`, `\w`, `\s`, `\b`, and `.` become the ECMA classes (inside character classes too),
   `(?<name>` becomes `(?P<name>`, and `\k<name>` becomes `(?P=name)`. Anything not recognized is refused with a
   `ConfigurationError` naming the **schema path** and never the value: Python-only syntax (`(?P<`, inline flags,
   `(?#`, `\A`, `\Z`, atomic groups, possessive quantifiers, conditionals), unsupported constructs (`\p{...}`, variable-width
   lookbehind). A pattern reached only through a `$ref` is checked in `validator_for`.
2. The validator is `jsonschema.validators.extend(Draft202012Validator, {"pattern": ecma_pattern})`, whose keyword function
   runs `re.search` on the translated, cached program. `format` is asserted only for the formats `jsonschema`'s `FormatChecker` knows without extra packages, which is a stated deviation from the reference (F-SCHEMA-01): a malformed `date-time` can pass the schema and is then rejected when it decodes into the typed field.

The translator is bounded (a tokenizer and an allow-list) and is covered by the conformance corpus. The residual risk, a
pathological developer pattern matching model-controlled text with `re`'s backtracking, is an open question.

Local-only keywords (`if`, `then`, `else`, `dependentRequired`, `dependentSchemas`) are held in the local schema and removed,
recursively through `properties`, `items`, `prefixItems`, `anyOf`, and `$defs` (but never inside `enum`, `const`, or `default`
data), to make the wire schema.

### Layout, extras, and versions

- **Minimum Python: 3.11.** It gives `StrEnum`, `typing.Self`, `Unpack`, `asyncio.timeout`, `asyncio.TaskGroup`, starred
  `tuple[...]` subscripts, and `ExceptionGroup`. CPython 3.10 reaches end of life in October 2026, so the implementation tracks supported
  releases the way the Ruby gem tracks supported Rubies. CI covers every supported minor (3.11 to the current release,
  including a free-threaded build).
- `py.typed` ships in the wheel. `from __future__ import annotations` is used, and `typing_extensions` is imported only
  under `TYPE_CHECKING`, so it is not a dependency.
- Names: the import is `squishling`, and the PyPI distribution names are TBD. Versions track the **spec version**
  with per-package patch levels.

```toml
[project]
# Illustrative: the PyPI name is TBD.
name = "squishling"
requires-python = ">=3.11"
dependencies = ["jsonschema>=4.18,<5"]

[project.optional-dependencies]
pydantic = ["pydantic>=2.7,<3"]

[project.scripts]
squishling = "squishling.__main__:main"

[build-system]
requires = ["hatchling"]
build-backend = "hatchling.build"

# In the pyproject.toml of any package that provides an adapter (none ships in the initial scope):
[project.entry-points."squishling.adapters"]
my_adapter = "my_package:MyAdapter"
```

A named adapter is loaded lazily from the entry-point group on first lookup, so nothing is imported at
startup and `SQUISHLING_ADAPTER` is read only at resolution.

### Tooling and style

Everything here is **development-only**. The tools live in the `dev` dependency group of `pyproject.toml` (PEP 735,
resolved by `uv`), never in `dependencies` or an extra, so none of it reaches the wheel or the Dependency budget's
required rows (P10, INV-26). The one-command equivalent of the Ruby gem's `bundle exec rake` is `uv run nox`.

| Concern | Tools, flags, and thresholds | Why |
|---|---|---|
| Formatter | `ruff format`, its Black-compatible profile: line width 88, 4-space indent, double quotes, magic trailing comma, LF, `docstring-code-format = true`. Check mode: `ruff format --check src tests`. Import order is lint rule `I`, not a second formatter. | The ecosystem default, and one tool in place of black and isort, so nothing can disagree with it. |
| Linter and static analysis | `ruff check`, any finding fails CI. `select` is `E W F I N UP B A C4 C90 ANN ASYNC BLE G LOG PERF PGH PT RET RUF S SIM T20 TC`, with `target-version = "py311"`. Suppressions: a targeted `# noqa: CODE` only (`PGH004`), an unused one fails (`RUF100`), and the reason sits on the line above (see the conventions below). | One fast tool for the whole set. `S`, `BLE`, `T20`, `G`, and `LOG` back INV-09 and INV-24: no swallowed exceptions, no prints, no interpolated log text. |
| Type and nullability checking | `mypy --strict` on `src`, `tests`, and `examples`, plus `warn_unreachable` and the error codes `ignore-without-code`, `redundant-expr`, and `truthy-bool`. `pyright` in `strict` mode on `src` and `tests/typing`, with `reportUnnecessaryTypeIgnoreComment`. `empty-body` is disabled only for modules of units (section 12). | Section 1 promises both checkers see real signatures, so both run. `X \| None` is checked as nullability, and `tests/typing` uses `assert_type` and expected-error lines to prove the `Handoff` and F-LAYER-05 type errors. |
| Test framework | `pytest>=8` with plain `assert`, `pytest-asyncio` in `auto` mode, and `pytest-xdist` (`-n auto`). Options: `--strict-markers --strict-config`, `filterwarnings = ["error"]`, `xfail_strict = true`. An autouse `conftest.py` fixture installs `FakeAdapter` and calls `forbid_provider_calls()`, so a test that reaches a provider fails. Live tests in `examples/` carry `@pytest.mark.live`, are excluded by default, and run with `nox -s live`, never in CI. | The scripted adapter is a real adapter (INV-25), so no mocking library is needed. Warnings and stray markers are errors, never noise. |
| Property or fuzz tests | `hypothesis>=6`, profiles `ci` (500 examples, `derandomize=True`, `deadline=None`) and `dev` (50). Targets: the reply parser (fences, `NaN`/`Infinity`, depth), strict-schema derivation and the gate (every derived schema passes, every lax mutation is refused), the ECMA-262 `pattern` translator (only `ConfigurationError`, never another exception), `Payload.build` (plain JSON out, no file bytes), and `Secret` (absent from `repr`, pickle, and `json`). | These parse or guard untrusted text, where example tests miss the odd input. A fixed seed keeps a CI failure reproducible. |
| Conformance runner | `tests/test_conformance.py` parametrizes `conformance/**/*.json` (the shared repo as a submodule pinned to a commit) with the fixture `id` as the test id, and calls the same `run_case` as `python -m squishling.conformance`. A fixture the implementation cannot run is a failure, never a skip. | The suite is what proves the implementations agree (guide section 8), and a pinned commit makes a new fixture a reviewed change. |
| Coverage | `coverage.py` through `pytest-cov`, `branch = true`, `fail_under = 95`. The only exclusions are `if TYPE_CHECKING:` and `@overload`. The floor is raised as coverage grows and never lowered to get green. | Branch coverage catches the untested failure paths that matter most in an error-taxonomy library. |
| Duplication and complexity | Ruff `C901` with `max-complexity = 10`, and `pylint --disable=all --enable=duplicate-code --min-similarity-lines=6 --ignore-imports=y --ignore-docstrings=y --ignore-comments=y src tests`. Any finding fails, and tests are included. | The counterpart of the exhale gate (`--include-tests`). `pylint` runs only this one checker, so it adds no second linter. |
| Supply chain | `uv.lock` is committed and CI runs `uv sync --locked`. `pip-audit --strict --disable-pip` audits the `uv export --locked` output (runtime closure and dev group, separately). `pip-licenses --allow-only` (MIT, BSD, Apache-2.0, MPL-2.0, ISC, PSF) runs on a clean install of the wheel. `uv build`, `twine check --strict`, then a smoke test in a clean venv: `squishling.verify()`, `python -m squishling --help`, and an assertion that the wheel's `Requires-Dist` without extras is only `jsonschema`. Actions are pinned by commit SHA, and releases use PyPI Trusted Publishing from a version tag. | The lockfile makes CI reproducible, the audit and licenses cover the five-package closure, and the wheel check is INV-26 as a test. |
| Docs snippets | `ruff format --check --preview README.md docs` (Markdown support is preview-only, so `ruff` is pinned in `uv.lock`), and `pytest --markdown-docs README.md docs` runs each `python` block against `FakeAdapter`. A fragment that cannot run is fenced `python notest` and is still format-checked. | The guide requires snippets that cannot rot, and the same formatter keeps them as the formatter would leave them. |
| CI matrix | GitHub Actions. Ubuntu runs Python 3.11 (the minimum), 3.12, 3.13, 3.14 (the newest stable at the time of writing), and `3.14t` (free-threaded). macOS and Windows run 3.11 and the newest. One more 3.11 job installs with `--resolution lowest-direct` to prove the dependency floors. Format, lint, types, docs, duplication, and audit run once, on 3.11. | It covers every supported minor (section 13, Layout) and the free-threaded build behind INV-21, on the three platforms users have. |
| One command | `uv run nox`, which runs the sessions `format`, `lint`, `types`, `tests` (every interpreter), `docs`, `dupes`, `audit`, and `build` in that order. `uv run nox -s "tests-3.12"` runs one interpreter, and CI calls the same sessions. | It is the implementation's `rake`: CI and a contributor run the same thing. |

**Configuration sketch** (the key lines only; the real files carry the same settings).

```ini
# .editorconfig
root = true

[*]
charset = utf-8
end_of_line = lf
indent_style = space
indent_size = 4
insert_final_newline = true
trim_trailing_whitespace = true

[*.{yml,yaml,json}]
indent_size = 2

[*.md]
trim_trailing_whitespace = false
```

```toml
# pyproject.toml (development settings; none of it ships in the wheel)
[dependency-groups]
dev = [
    "hypothesis>=6",
    "mypy>=1.13",
    "nox>=2024.10",
    "pip-audit>=2.7",
    "pip-licenses>=5",
    "pylint>=3.3",
    "pyright>=1.1.380",
    "pytest>=8",
    "pytest-asyncio>=0.24",
    "pytest-cov>=6",
    "pytest-markdown-docs>=0.9",
    "pytest-xdist>=3.6",
    "ruff>=0.15,<0.16",
    "twine>=5",
]

[tool.ruff]
line-length = 88
target-version = "py311"

[tool.ruff.format]
docstring-code-format = true

[tool.ruff.lint]
select = [
    "E", "W", "F", "I", "N", "UP", "B", "A", "C4", "C90", "ANN", "ASYNC",
    "BLE", "G", "LOG", "PERF", "PGH", "PT", "RET", "RUF", "S", "SIM", "T20", "TC",
]

[tool.ruff.lint.mccabe]
max-complexity = 10

[tool.ruff.lint.isort]
known-first-party = ["squishling"]

[tool.ruff.lint.per-file-ignores]
"tests/**" = ["S101"]
"examples/**" = ["T201"]

[tool.mypy]
strict = true
python_version = "3.11"
warn_unreachable = true
enable_error_code = ["ignore-without-code", "redundant-expr", "truthy-bool"]

[[tool.mypy.overrides]]
module = ["tests.units.*", "examples.*"]
disable_error_code = ["empty-body"]

[tool.pyright]
typeCheckingMode = "strict"
pythonVersion = "3.11"
include = ["src", "tests/typing"]
reportUnnecessaryTypeIgnoreComment = true

[tool.pytest.ini_options]
asyncio_mode = "auto"
asyncio_default_fixture_loop_scope = "function"
addopts = "--strict-markers --strict-config -ra -m 'not live'"
filterwarnings = ["error"]
xfail_strict = true
markers = [
    "live: calls a real provider; never run in CI",
    "covers(*ids): the F-* and INV-* IDs this test proves",
]

[tool.coverage.run]
branch = true
source = ["squishling"]

[tool.coverage.report]
fail_under = 95
exclude_also = ["if TYPE_CHECKING:", "@overload"]
```

```python
# noxfile.py
import nox

nox.options.default_venv_backend = "uv"
nox.options.sessions = [
    "format",
    "lint",
    "types",
    "tests",
    "docs",
    "dupes",
    "audit",
    "build",
]
PYTHONS = ["3.11", "3.12", "3.13", "3.14", "3.14t"]


# The lint, types, docs, dupes, audit, and build sessions follow the same shape.
def sync(session: nox.Session) -> None:
    env = {"UV_PROJECT_ENVIRONMENT": str(session.virtualenv.location)}
    session.run_install("uv", "sync", "--locked", env=env)


@nox.session(name="format")
def format_check(session: nox.Session) -> None:
    sync(session)
    session.run("ruff", "format", "--check", "src", "tests", "noxfile.py")


@nox.session(python=PYTHONS)
def tests(session: nox.Session) -> None:
    sync(session)
    session.run("pytest", "--cov", "-n", "auto", *session.posargs)
```

```python
# tests/conftest.py
import os
from collections.abc import Iterator

import pytest
from hypothesis import settings

from squishling.testing import FakeAdapter, forbid_provider_calls

settings.register_profile("ci", max_examples=500, derandomize=True, deadline=None)
settings.register_profile("dev", max_examples=50)
settings.load_profile(os.environ.get("HYPOTHESIS_PROFILE", "dev"))


@pytest.fixture(autouse=True, scope="session")
def _no_provider_calls() -> None:
    forbid_provider_calls()


@pytest.fixture
def fake() -> Iterator[FakeAdapter]:
    adapter = FakeAdapter()
    with adapter.installed():
        yield adapter
```

**Style conventions**, fitted to this spec's API.

- **Units and companions.** A unit is a `snake_case` verb phrase (`triage`, `parse_invoice`). A companion is named for the rule
  it enforces (`enterprise_never_low`, `not_routine`, `safe_default`) and sits right after its unit, in the order `when`,
  `validate`, `fallback`. Result types and unit classes are `CamelCase` nouns (`Triage`, `Invoice`, `TicketTriager`), and
  results are frozen dataclasses with `slots=True`.
- **Wire names.** A field's name is its wire name in `snake_case` (P11), so `Meta(name=...)` is used only when a wire
  name cannot be a Python identifier. A trailing underscore escapes a keyword in a *parameter* (`as_`), never in a field.
  No field or parameter starts with `_`.
- **Annotations.** Write `X | None`, `list[X]`, and `collections.abc` types, never `Optional` or `typing.List`. The
  package modules use `from __future__ import annotations`. Examples and docs do not, so a snippet runs as written. Every
  public function is fully annotated, `Any` appears only inside a container (`Mapping[str, Any]`), and a callback typed
  `Callable[..., X]` is the one sanctioned loose type (section 12).
- **Tests.** Files are `test_<unit or feature>.py` and functions are `test_<subject>_<behavior>`
  (`test_enterprise_low_is_retried`). A test that proves a feature or invariant carries
  `@pytest.mark.covers("F-ROUTE-01", "INV-04")`, the same IDs a conformance fixture lists in `covers`. Tests use the fake
  adapter, never `unittest.mock`, and a test is never skipped, xfailed, or loosened to get green.
- **Suppressions.** A `# noqa` names its rule code and a `# type: ignore` names its mypy code (`ignore-without-code`).
  The reason goes on the line above, in a comment that starts with `why:`, so a reviewer reads it before the suppression.
  Per-file ignores live only in `pyproject.toml`, next to a comment. `except Exception: pass` is never a suppression
  (`S110`, `BLE001`): a handler names the taxonomy classes it means (INV-24).
- **Docstrings.** A unit's docstring is its purpose and is sent to the provider (section 2), so it is one imperative
  sentence about the task. Other public docstrings are Google style, and code inside them is formatted by Ruff.
- **Docs snippets.** Written as the formatter leaves them (no hand-aligned columns, no trailing comment that pushes a line
  past 88 columns: put it on the line above). Runnable blocks import what they use. Illustrative fragments are fenced
  `python notest`.

## 14. Invariant conformance

| ID | How this design satisfies it |
|---|---|
| INV-01 | The walker derives a schema with all keys required and `additionalProperties: false`, nullable as `anyOf` with `null`. An independent gate walks the wire schema, every `$ref` target and branch included, and refuses a lax one. There is no `strict` keyword. |
| INV-02 | Only `squishling.adapters.*` touches a provider or an HTTP client. Adapters are `Protocol`s with a stateless `complete`, safe on worker threads. One `register_adapter` registry serves built-ins, entry points, and custom adapters. |
| INV-03 | The adapter chooses `LLMError`, `RateLimitError`, `ConfigurationError`, or `RequestRejectedError` (via `http_failure` and `context_length`). The engine matches on exception classes only and never reads a status or message. |
| INV-04 | Every body and fallback return is serialized with `to_data`, validated against the local schema, and rebuilt by the same front end as LLM output (section 5). |
| INV-05 | `jsonschema` validates locally against the full schema. Local-only keywords never reach the wire. `pattern` is translated from ECMA-262, and unsupported syntax is a `ConfigurationError` at build. |
| INV-06 | The `Step` list is the only attempt count. `model=` and `escalation=` are exclusive, and a level replaces rather than merges. |
| INV-07 | The budget is read before each request from the call's tally, which is lock-guarded and updated from responses. A request in flight is never cut short. |
| INV-08 | One `SquishlingError` base in the tree of section 8. User exceptions, `CancelledError`, and `KeyboardInterrupt` propagate unwrapped. |
| INV-09 | Messages and `logging` fields carry paths, positions, and class names. `raw` is an attribute only, and Pydantic errors are rebuilt without `input_value`. The other channels are the opt-in `squawk`, an agent's `report`, and the apprentice report. |
| INV-10 | The shadow run is a separate `Run` on a copied context and inputs. Every failure goes to `report(error=)` and a log warning, never to the caller. |
| INV-11 | `Challenger` has no field for types, validators, the fallback, `when`, or sanitizers. `output_overrides` changes rules only. Assignment is a stateless hash, and a failing challenger reverts. |
| INV-12 | `Run` gives each call a UUID and each request `f"{call_id}.{n}"`, under a lock. The ids go to agents, `squawk`, and reports, never to the provider. |
| INV-13 | `Invoker` sends one final stopped report for a `BudgetExhaustedError` or `DisagreementError`, tracked per error object so an outer call does not repeat it. |
| INV-14 | `Payload.build` normalizes, sanitizes, then serializes, as one `InputRejectedError` of paths, on the caller's context. |
| INV-15 | `Image` and `Document` hold bytes in a private slot with refusing `__reduce__`, `__copy__`, and `repr`. Bytes leave only in the provider request. |
| INV-16 | Only parameters, `Context[...]`/`context=` names, a handoff's `context=`, and `Source(...)` are sent. A non-plain object is a `ConfigurationError` unless it defines `__squishling__`. |
| INV-17 | `default_cache` is `"system"`. The request-wide point is opt-in, and `Cache.scope` never reaches a provider. |
| INV-18 | `Params.RESERVED` (model, messages, structured-output format, tools, stream, `cache_control`) is refused at declaration. |
| INV-19 | The decorator adds no names to a user's class. A `Unit` method that shadows an inherited non-`Unit` attribute is refused at class creation. |
| INV-20 | `verify()` builds and inspects only. It runs no body, validator, or `complete`. The CLI imports modules and calls no unit. |
| INV-21 | `ContextVar` routing state, `threading.Lock` on shared state, and callbacks always on the caller's context. Only `complete` runs on workers, with a copied context. |
| INV-22 | `Call` and `Usage` are metadata and counts. Output reaches an agent only through a `report` it defines, gated by `squawk` settings. |
| INV-23 | There is one `fallback`. `Rescue` is a handoff from the body, harnesses raise taxonomy errors, and `Run` refuses a harness result it did not produce. |
| INV-24 | The engine's retry, escalation, and fallback paths filter on `InvalidOutputError` and `LLMError`, and a `ConfigurationError` or `InputRejectedError` propagates. |
| INV-25 | `FakeAdapter` implements `Adapter`. It needs no mocking library or test framework, and its errors derive from `Exception`, outside the taxonomy. |
| INV-26 | One required package (`jsonschema`) and the standard library. No provider SDK or HTTP client library in core. Dev tools stay out of the wheel. |
| INV-27 | A `Secret` holds credentials. The adapter raises `from` a `ProviderFailure` and clears `__context__` by raising outside any `except` block. Provider text, bodies, and keys never enter an exception or a log. |

## 15. Deviations from Ruby, and open questions

### Deviations

| # | Deviation | Why |
|---|---|---|
| 1 | The function is the unit and the class is optional. | Python's natural unit (guide section 3). |
| 2 | Callbacks receive keyword-filtered inputs, not an `Inputs` record (P5). | It is the Python idiom (pytest, FastAPI), and `verify()` checks the names. The cost is that the type checker cannot see the subset. |
| 3 | `result.squished?` is `triage.detailed(...).squished`. | P12: the user's type stays clean. |
| 4 | No `Klass.call(...)` shorthand, no `result()` builder, no `[]`/`to_h` on results. | Native construction and `to_data`. |
| 5 | `squish!` is an injected first parameter, so it cannot be called from "anywhere on the same object". | Explicit scope (P5). It can be passed to helpers. |
| 6 | `squish_rescue` is the `rescue=` keyword. | It carries no function. |
| 7 | A union of object branches is typed by a required `type: Literal[...]` discriminator (F-SCHEMA-12), not plain hashes. | A typed result in the native type system. |
| 8 | Dataclass and Pydantic defaults are allowed but never emitted. | Python-side construction convenience, with strict wire parity. |
| 9 | Only passed arguments go on the wire, not defaulted ones. | Wire parity with the reference. |
| 10 | `order=` is not implemented, and `capture_context`/`with_context` are unnecessary. | No legacy callers, and `contextvars` copy automatically. |
| 11 | An image URL needs `Image.from_url`. | Python has no URI type that is a safe signal. |
| 12 | Python 3.11 is the floor. | 3.10 reaches end of life in 2026. |
| 13 | Adapters are discovered through entry points. | An addition that does not change the registry's semantics. |
| 14 | `verify` imports modules to find units. | Python registers units at decoration time. |

### Open questions

1. **Is Pydantic required?** Recommendation: no, an extra, as above. Revisit if telemetry shows most installs add the extra.
   *Alternative:* require it and drop the in-house type walker for dataclasses.
2. **`jsonschema` and `rpds-py` versus a closed-keyword in-house validator.** `rpds-py` is a compiled wheel. A validator
   limited to the keywords Squishling emits would reach zero required dependencies, but the guide prefers a library for
   this security-relevant job. Recommendation: stay with `jsonschema`, and revisit once the conformance corpus is large
   enough to certify a replacement.
3. **Docstring as purpose.** It reads best and makes Stage B purely additive, but it sends the docstring to a provider and
   fails under `-OO`. Recommendation: keep the fallback with the loud decoration-time error, and watch for a flag
   `docstring_purpose=False` on `configure`.
4. **`mypy` `[empty-body]`.** A stub body needs one setting per project. Recommendation: document it. No plugin can
   suppress it.
5. **Handoff typing.** The first-parameter `Concatenate` overloads give a fully typed unit, but they make the class-form
   overloads (`self` first, then `Handoff`) complex. Alternative: a keyword-only `handoff: Handoff = HANDOFF` default.
6. **Manual-drive sync twin.** It avoids an event loop, but an `async` callback that truly suspends is refused in sync
   calls. Recommendation: ship it, with a clear error. Reconsider `anyio` only if users report this often.
7. **ReDoS.** `re` has no timeout, and a bad developer pattern runs on model output. Candidates: an optional `google-re2`
   engine for `pattern` where the syntax allows, or a size cap on matched strings. Undecided.
8. **Distribution names.** `squishling` on PyPI is unconfirmed, and the optional integration packages are
   illustrative.
9. **The stdlib adapter's limits.** The initial adapter has no connection pool, no HTTP/2, no proxy environment, and a
   cancelled async call frees its worker thread within about a second (section 8). Recommendation: accept this for the
   initial scope. If users need more, an optional alternate transport adapter (`squishling-httpx`) is a later candidate,
   on demand and with no commitment (section 13).
