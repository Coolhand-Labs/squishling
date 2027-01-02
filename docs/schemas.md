# Output schemas and typed results

## Declaring a schema

`output_schema` (and `squish`) accept any of:

- a [Schematist](https://github.com/crmne/schematist) DSL block (the schema DSL RubyLLM 2.0 uses)
- a `Schematist::Schema` subclass (`RubyLLM::Schema` too, if your app uses the `ruby_llm-schema` shim)
- a raw JSON Schema `Hash`

```ruby
output_schema do
  string :invoice_number
  number :total
  array :line_items do
    object do
      string :description
      number :amount
    end
  end
end

output_schema InvoiceSchema   # class InvoiceSchema < Schematist::Schema

output_schema(
  type: "object",
  properties: { sentiment: { type: "string", enum: %w[positive negative neutral] } },
  required: ["sentiment"],
  additionalProperties: false
)
```

A raw schema's `$ref`s must point inside the schema (`"#/$defs/address"`). Squishling resolves them when it builds the
schema, so one that points nowhere (a remote URI, which is never fetched, or a `$defs` entry that doesn't exist)
raises `Squishling::ConfigurationError` then, and [`Squishling.verify`](verifying.md) reports it, instead of failing on
the first response. So does one that leads back to itself while still describing the same value (an alias of itself, or a
union that includes itself), since no output could ever be checked against it. Recursion through an object's
`properties` or an array's `items` is fine.

## Describing fields

Every DSL type, and `optional`, takes a `description:`. It is sent to the provider as guidance for that field
and isn't enforced; validation is by type and shape only.

**Best practice:** put per-field guidance here rather than in the `purpose`. The description travels with the
field in the schema the model fills in, so the instruction sits right where the value goes and next to the type
or `enum` it explains. The purpose can then stay short and about the goal. For rules that must hold, use an
`enum`, a field's [`validate:`](#rules-for-one-field-validate), or `squish_validate`; a description is a request, not a guarantee.

```ruby
output_schema do
  string :language, description: "Lowercase language name, e.g. 'ruby'."
  optional(:regex, description: "The proposed regex source, without delimiters or flags.") { string }
end
```

### Rules for one field (`validate:`)

A rule that governs one field can sit on the field, so the prompt and the check can't drift apart. `validate:` takes
a callable that gets the field's value and the method's inputs as keywords, and returns what
[`squish_validate`](failures.md#output-checks-squish_validate) accepts: `nil` or `true` to pass, `false`, a String, or
an Array of Strings. If the rule also responds to `#description`, that text is appended to the field's `description:`,
so the model reads the rule it will be held to.

```ruby
output_schema do
  optional(:system_prompt_pattern,
           description: "Regex for the system prompt, or null if there is none.",
           validate: Regex::PatternRule.new) { string }   # PatternRule#description: "At most 2000 characters, one line."
  string :source_file, validate: ->(value, files:, **) { "must be one of the offered files" unless files.any? { _1[:path] == value } }
end
```

- It runs after the schema check, before `squish_validate`. Every failing field is reported in one re-ask, each message
  prefixed with the field name (`source_file: must be one of the offered files`), as
  [`InvalidOutputError#error_details`](failures.md) entries with source `:validator`. Keep messages to the field and
  the constraint, never the model's value.
- Put the field's description in `description:` (not in a `description` set inside its block): when the rule has its
  own description, the keyword is the one that is kept and extended.
- A field the model left `null` (an `optional` one) isn't checked.
- A Proc runs against the instance, like `squish_validate`; any other callable is called directly. Both get all of
  the method's inputs as keywords, so a lambda needs `**` (or every input named).
- Like `squish_validate`, it doesn't run on a value a `squish_fallback` returns, or one the hardened path returns
  unless the class holds [both paths](failures.md#when-the-hardened-path-fails) to the same rules (`both_paths`). A rule is a
  plain callable, so a method can call the same one itself.
- It works only on the schema's own top-level fields, not inside a nested `object`, array items, or a `given` block,
  and not on `raw`. A `validate:` there, on an unnamed field, or with something that isn't callable raises
  `ConfigurationError` when the class is defined. Use `squish_validate` for those and for rules that span fields. A
  prebuilt `Schematist::Schema` class opts in with `extend Squishling::FieldValidation`; a raw Hash schema can't carry
  rules.
- `Squishling.verify` checks that each rule is callable and that a Proc's required keywords are inputs of the method.

## Strict schemas only

Squishling only supports **strict** output schemas: it always asks the adapter for strict structured output (the
OpenAI-compatible adapter's `structured_output: :json_object` and `:none` modes are the explicit exception, for servers
that lack it, where the schema goes into the prompt instead), and a schema declaring `strict: false` raises
`Squishling::ConfigurationError`. Squishling validates every answer against the schema either way. RubyLLM 2.0 on its own would send a
schema with optional properties non-strict; Squishling always sets the flag explicitly, so it stays strict.

### What Squishling checks in a raw schema

The DSL generates strict schemas for you, as long as you don't mark fields `required: false`. Use `optional` instead
(below). A raw Hash schema (or anything built from one) is checked when Squishling builds it, and
[`Squishling.verify`](verifying.md) reports the same problems. **Every object schema that declares `properties` must
list all of them in `required` and set `additionalProperties: false`.** Without that, `{}` or an object with extra keys
would pass validation, and the typed result would hold a `nil` in a field that says `integer`, or silently drop the extra
keys. A schema that breaks the rule raises `Squishling::ConfigurationError` naming each place by JSON path and what it
lacks, never a value from the schema:

```
output_schema isn't strict: # doesn't list n in `required`; #/properties/home must set `additionalProperties: false` (it is absent). ...
```

- **Where it looks:** the root, every nested property, array `items` (and `prefixItems`), `$defs`/`definitions`, every
  `anyOf`/`oneOf`/`allOf` branch (the branch of an `optional` included), and every `$ref` target inside the schema,
  wherever it is kept. Any other place a schema can sit (`not`, `contains`, `propertyNames`, `additionalItems`) is checked
  the same way, since it is sent to the provider as written. A `$defs` entry that nothing refers to is checked too, for
  the same reason.
- **What it accepts:** `additionalProperties: false` only. `true`, a schema, or no keyword at all are refused, and so is
  `patternProperties` next to `properties`, since both allow keys the result would drop.
- **"Not provided":** make the field nullable instead of leaving it out: `type: ["string", "null"]`, or
  `anyOf: [<schema>, { type: "null" }]` (what the DSL's `optional` emits). The key stays in `required`.
- **What it leaves alone:** an object that declares no `properties` (a bare `type: "object"`, or a free-form map described
  by an `additionalProperties` schema) has no keys to require and builds no typed result, so it is accepted. Strict mode
  at some providers refuses such a map, so use a fixed set of properties when you can. The conditional keywords
  (`if`/`then`/`else`, `dependentRequired`, `dependentSchemas`) are enforced locally and never sent, so they aren't checked
  either, and neither is literal data (`enum`, `const`, `default`, `examples`).
- **`allOf`:** each branch that declares `properties` has to be strict by itself, so parts of an `allOf` that declare
  different properties can't all be satisfied at once (each one forbids the other's keys). Declare one object instead,
  or give the parts the same properties.

Migrating a raw schema that now raises: add `"required": [<every property name>]` and `"additionalProperties": false`
to each object it names, and turn a field that may be missing into a nullable one.

Not every provider enforces strict mode server-side (Anthropic, for example, doesn't receive the flag), so
Squishling validates every result itself. See [Failure handling](failures.md).

### Keywords must hold the right kind of value

A raw schema's keywords have to hold what JSON Schema gives them: a schema (an object, or `true`/`false`) for `items`,
`not`, `contains`, `additionalProperties` and the like; a list of schemas for `anyOf`, `oneOf`, `allOf`, and
`prefixItems`; a map of names to schemas for `properties`, `patternProperties`, `$defs`/`definitions`, and
`dependentSchemas`; a list of Strings for `required`; a list for `enum`; a String or list of Strings for `type`; a
String for `$ref`; and a number for the numeric limits (`minItems`, `maximum`, ...). One that doesn't (`properties: "x"`,
`items: 5`) raises a `ConfigurationError` when the schema is built, and `Squishling.verify` reports it, naming the JSON path
(`#/properties/tags/prefixItems must be a list of schemas`) and never the value. Boolean schemas and the older drafts'
list form of `items` are fine. Data (`enum`, `const`, `default`, `examples`, and extension keywords such as `x-ui`) isn't
checked.

## Typed results

Object schemas produce `Data` result classes, and nested objects become nested `Data`. Both paths of a
squished method return the same class. In a `tuple`, each of the first positions (`prefixItems`) is typed by its
own schema, so an object there is a nested `Data` too, and the rest, when the tuple has `of:` (`items`), by `of:`.
A tuple without `of:` has only its first positions.

```ruby
r = InvoiceParser.call(client_name: "globex", data: csv)
r.total                          # => 1250.0
r[:total]                        # => 1250.0
r.line_items.first.description   # nested Data
r.to_h                           # deep Hash with symbol keys
r.squished?                      # => true when it came from the LLM
```

An `integer` field always holds a Ruby `Integer`. JSON Schema accepts an integral float such as `3.0` or `1e3` as an
integer, so a model reply or a hardened return of `3.0` is valid, and Squishling turns it into `3` in the result (on both
paths, including nullable integers, array items, nested objects, and the integer branch of a union). `3.5` is still
invalid. A `number` field keeps whatever it was given, `3.0` or `3`.

A property can't share a name with a method the result depends on, because the `Data` member would replace it.
Squishling raises `ConfigurationError` when the schema is built (before any request), naming the clashing
fields; rename them (`class` to `ticket_class`). The reserved names are `class`, `is_a?`, `kind_of?`, `instance_of?`, `hash`, `inspect`, `to_s`,
`to_h`, `members`, `with`, `dup`, `send`, `public_send`, `eql?`, `equal?`, `==`, `!=`, `!`, `[]`, `squished?`, `object_id`,
`deconstruct_keys`, `respond_to?`, the implicit conversions `to_ary`, `to_str`, `to_hash` and `to_proc`, the serialization hooks
(`to_json`, `as_json`, `to_yaml`, `encode_with`, `init_with`, `marshal_dump`, `marshal_load`, `_dump`), Squishling's own
`to_squishling`, and a few Ruby and Squishling internals (`initialize*`, `__send__`, `squishling_squished`).
Other names, such as `method`, `format`, or `type`, work as usual. This applies to nested objects and array items too,
including the first positions of a `tuple`, with or without `of:`.

With a hand-written Hash schema, every object schema that becomes a result (and so a nested result) must also say
`type: "object"`; `allOf` parts and unions with several non-null branches aren't typed, so they are exempt. A schema with
`properties` alone accepts a String or Array too (JSON Schema applies `properties` only to objects), which would end
up in the typed result where a nested result belongs. Squishling raises `ConfigurationError` when the schema is built
(and `Squishling.verify` reports it) for the root, a nested property, array `items`, the first positions of a
`tuple` (`prefixItems`, with or without `of:`), the object branch of an `optional`, or a `$ref` target. A union that
includes it, like `["object", "null"]`, is fine. The DSL always sets the type for you.

On the hardened path, return a `Hash` or build the result with `result(...)`. Either way it's validated
against the schema, and so is anything else you return (`nil`, a string, another schema's result), which raises
`Squishling::InvalidOutputError` unless it matches.

## Optional vs. empty

Strict mode requires **every key to be present**, so a field can't be left out. To say "not provided", make the
field nullable with the DSL's `optional`. The key stays required, but its value may be `null`:

```ruby
output_schema do
  array :symptoms, of: :string      # always a list; [] means "none"
  optional :allergies, description: "[] if the record says none; null if it doesn't mention allergies" do
    array of: :string
  end
  optional :vitals do               # a typed Data object, or nil
    object do
      integer :heart_rate
    end
  end
end
```

`optional` produces `anyOf: [<schema>, {type: "null"}]`, which is strict-compatible. Squishling types the non-null
branch as usual: `vitals` is a `Data` object or `nil`, and a list of objects is a list of `Data` objects. In a raw
JSON Schema, `type: ["array", "null"]` works too. A union with more than one non-null branch is ambiguous, so its
values come back as plain hashes. If you need the model to tell "none" apart from "not mentioned", say so in the field's
`description:`, as `allergies` does above.

## What a reply is allowed to be

A reply is JSON, and nothing else: an object that matches the schema. A reply in a markdown code fence
(```` ```json ... ``` ````), prose around the JSON, or a second document is **invalid output** (`response was not valid
JSON`), retried or escalated like any other bad reply. The one tolerance, off by default, is a single code fence
around the whole reply: `code_fence: true` on an escalation step, a class, a method, or `config.default_code_fence`.
When it is on, the language accepted is the JSON plus exactly one wrapper (optional whitespace, a line of three
backticks with an optional `json`, the JSON, a line of three backticks, optional whitespace); text around the fence is
still rejected, and what is inside is validated as strictly as any reply. See
[Code-fenced replies](configuration.md#code-fenced-replies-code_fence).

A model or server with no native structured output (the [OpenAI-compatible adapter](adapters.md) with
`structured_output: :json_object` or `:none`, where the schema is only in the prompt) is the case that may need the
opt-in: such models often fence their JSON. A provider's strict structured output returns bare JSON, so leave it off there,
and a model that fences anyway shows as rejections in `squawk` instead of hiding in it.

## Contracts beyond the schema

Every response is validated against the full schema, so some contracts are already enforced:

- **A non-`optional` field can't be `null`.** `string :reason` rejects `"reason": null`. Make a field `optional` only
  when "not provided" is a real answer.
- **Per-field rules** declared with [`validate:`](#rules-for-one-field-validate) are checked locally.
- **Constraints** such as `enum`, `min_length`, `pattern`, `minimum`, and `min_items` are checked locally, even where
  a provider's strict mode ignores them.

For rules that depend on another field, use Schematist's conditionals. A field can be nullable in general but
required when a condition holds:

```ruby
output_schema do
  string :status, enum: %w[approved rejected]
  optional(:reason) { string }                                  # nil is fine when approved...
  given(status: "rejected") { string :reason, min_length: 1 }   # ...but not when rejected
end
```

Providers' strict modes don't support conditional keywords (`if`/`then`/`else` from `given`, and `dependentRequired`/
`dependentSchemas` from `dependent`), so Squishling keeps them out of the schema it sends and enforces them itself.
Output that breaks a rule is rejected like any other invalid output: the call moves on to the next attempt in its
[escalation](configuration.md#models-and-escalation) with the errors. The model doesn't see these rules
up front, so state them in the `description:` of the field they govern (here `status`) or in your purpose. A
description declared inside a `given` block is local-only too, so it is never sent.

For a rule about one field that a schema can't express, use
[`validate:`](#rules-for-one-field-validate) on it. For anything that spans fields (sums, lookups against your data), use
[`squish_validate`](failures.md#output-checks-squish_validate).

### `pattern` takes ECMA-262 regular expressions

`pattern` (and the keys of `patternProperties`) follow JSON Schema: the regular expression is ECMA-262 (JavaScript)
syntax, and a pattern matches anywhere in the string unless it is anchored. `^` and `$` anchor the **whole string**,
never a line, so `^[a-z0-9-]+$` refuses `"ok\nrm -rf /"` and `"ok\n"`. (Ruby's own `^` and `$` match at every line
break, which would let a model smuggle text after a newline past the check.)

Ruby-only syntax isn't ECMA-262: `\A`, `\z`, `\Z`, `\h`, POSIX classes such as `[[:alpha:]]`, inline flags such as
`(?i)` and `(?i:...)`, atomic groups, possessive quantifiers, `(?#...)` comments, and `\G`, `\R`, and `\X`. (Lookahead,
lookbehind, and named groups are fine.) A schema that uses one raises a
`ConfigurationError` that names the pattern and, almost always, its place in the schema (for example
`#/properties/slug/pattern`) when it is built, so it also shows up in `Squishling.verify`, never on a call. Write the
ECMA-262 form instead: `^`/`$` for `\A`/`\z`, `[0-9a-fA-F]` for `\h`, `\p{L}` or `[A-Za-z]` for `[[:alpha:]]`.
Squishling applies no timeout to a pattern, so write ones that can't backtrack without bound.
