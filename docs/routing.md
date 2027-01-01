# Routing: hardened path or LLM

Every squished method call is routed to one of two paths: the method's own implementation (the *hardened* path)
or an LLM call (the *LLM* path). Both return the same validated, typed result.

The **hardened path** is the code you wrote for a method, with no model call. A call takes it when no `squish_when`
guard routes the call to the LLM, and the method has an implementation that doesn't hand off. "Hardened" means
*written as code*, not *proven robust*: that code can still call a clock, a database or an API, and its return value
is validated against the schema like LLM output. `squish_fallback` is not part of it: that is the last resort after
the LLM fails.

## Which methods are squished

- **`call`** is squished by default, and `InvoiceParser.call(...)` is shorthand for `new.call(...)`.
- **Any other method** is squished once you declare it with `squish :name, ...` (see [Entry points](#entry-points)).
- **Methods you don't declare are never wrapped.** They're plain Ruby, though a squished method can call them,
  and they can call `squish!` on its behalf.

## When a call goes to the LLM

A squished call takes the hardened path unless one of these sends it to the LLM:

| Trigger | Declared where | Decided |
|---|---|---|
| A `squish_when` (or `when:`) guard is truthy | class, or per method | before the hardened path runs, see [Guarding a hardened path](#guarding-a-hardened-path) |
| The method has no implementation: it isn't defined, or its own body raises `NotImplementedError` | the method body | when the implementation gives up |
| `squish!` | inside the method, e.g. in a `rescue` | after the implementation has partly run, see [Handing off to the LLM](#handing-off-to-the-llm-with-squish) |
| `squish_rescue` | class | when the implementation raises a declared error, see [Rescuing declared errors](#rescuing-declared-errors-with-squish_rescue) |
| `squish_validate both_paths: true` | class | when the hardened return is rejected by the schema or `squish_validate`, see [When the hardened path fails](failures.md#when-the-hardened-path-fails) |

With no guard and a working implementation, every call takes the hardened path. To run the LLM *alongside* it and
compare the two without changing what the caller gets, see [Apprentice mode](apprentice.md).

A guard receives the method's inputs as keywords and is evaluated against the instance, so it can read
instance state too. Accept `**` to ignore inputs you don't need.

```ruby
class InvoiceParser
  include Squishling
  # ...
  squish_when { |client_name:, **| !HARDENED_CLIENTS.include?(client_name) }
end

def summarize(text) = raise NotImplementedError   # elastic until someone writes it
```

When the hardened path runs, whatever it returns (a `Hash`, `nil`, a string, another schema's result, …)
is validated against the schema and turned into the same typed result the LLM path produces.
`squishling_result(...)` does the same explicitly; `result(...)` is a convenience alias, skipped when the class
already has a `result` (see [Naming and collisions](naming.md)). Invalid hardened-path output raises
`Squishling::InvalidOutputError` too (source "Deterministic"), so a hardened path can't silently drift from the contract;
with `squish_validate both_paths: true` the LLM is given the draft and the problems instead.

Only the method's own stub routes: a `NotImplementedError` raised directly in the method body (`raise
NotImplementedError` in a `def` or a `define_method` block, including one in a module prepended before
`include Squishling`, or in a squished parent reached through `super`). One raised by code the method calls
(a helper, another object, a block, or a `super` into a parent that isn't squished) is a bug in that code, not a
missing implementation, so it propagates and nothing is sent to the provider. Keep the `raise` in the method body:
a shared `not_implemented!` helper, or a decorator prepended before `include Squishling` that wraps the method with
its own `super` frame, hides the stub and the error propagates (use `squish_when { true }` or `squish!` to
send those calls to the LLM).

Each call is routed on its own, including a squished method that calls itself on smaller inputs (those
recursive calls must return schema-valid values too). A subclass
override that calls `super` is one call: it's routed once, at the subclass. A call to the method from its own
`squish_when` or `squish_fallback` (or a purpose proc) isn't routed again: it runs the
implementation, so a fallback can hand the input back to the hardened path with `call(**inputs)`. These inner calls
return a `Hash` as the typed result and any other value unchanged; only the outermost return is validated in full.

## Hardening a path

This is the workflow from [Elastic Software](https://everythingengineer.substack.com/p/beginners-write-software-with-ai):

1. Ship the class with purpose and a schema but no implementation. Every call goes to the LLM.
2. Watch which inputs carry the volume. `squished?` on each result tells you which path served it.
3. Write code for the high-volume cases and narrow `squish_when` so only the rest go to the LLM.

Callers never change, because both paths return the same result class.

To keep a particular model off certain inputs (a client that needs a BAA, say), give its escalation step an
`include_when:` Proc; see [Excluding a model per call](configuration.md#excluding-a-model-per-call).

## Guarding a hardened path

Ruby written from recorded calls can agree with the LLM on every recorded call and still silently ignore part of an
input it has never seen. A parser that picks out the first `Total:` line answers this invoice with 15,379.05, and the
schema is satisfied, nothing raises, so the LLM is never asked:

```
Total: 15,379.05 USD
Volume rebate: -25.00
Net Payable: 15,354.05 USD
```

A **guard** is a callable that gets the method's inputs as keywords (like a `squish_when` block) and is truthy when the
call should go to the LLM instead of the [hardened path](#hardening-a-path). `squish_when` takes a block, guards, or both, and
declarations stack:

```ruby
class InvoiceParser
  include Squishling

  purpose "Extract the invoice fields from the vendor's document."
  output_schema do
    string :invoice_number
    number :total, description: "The amount the customer has to pay."
  end

  squish_when Guards.unrecognized_lines(:document, known: [/\AInvoice #/, /\ATotal: /, /\ANet Payable: /])
  squish_when { |vendor:, **| !HARDENED_VENDORS.include?(vendor) }   # a block is a guard too

  def call(vendor:, document:) = ...
end
```

### What the LLM is told

When a built-in guard sends a call away, the LLM gets a short note and `hardened_failure_messages` ahead of the input: the
input's name and, in general terms, what the guard objected to, never the input's value. A block or a callable of your
own has nothing to say, so its calls carry the plain input. There is no `hardened_failure_result`, since the hardened
path never ran. This is on by default, and `squish_failure_context false` (or `config.failure_context = false`) turns it
off: see [What the LLM is told about the failure](failures.md#what-the-llm-is-told-about-the-failure-squish_failure_context).

### Built-in guards

Each reads one named input, and each fails closed: an input that is missing, or isn't what the guard can read, sends
the call to the LLM.

| Guard | Truthy when |
|---|---|
| `Guards.unrecognized_lines(input, known:)` | any non-blank line of a String matches none of the `known` patterns |
| `Guards.unknown_keys(input, known:)` | a Hash has a key that isn't in `known` |
| `Guards.violates(input, allowed:)` | the value isn't one of the `allowed` ones |
| `Guards.unexpected_type(input, *types)` | the value isn't an instance of any of the types |

- **`known:` for `unrecognized_lines`** is an Array of Regexp, one Regexp, or a Hash of name to Regexp (the guard uses
  the values). Each line is matched on its own, with its line ending removed, so write the patterns with `\A`, and
  with `\z` (or `$`) when a line that only starts that way shouldn't count. Each pattern is held as a copy with a
  one-second timeout (`Guards::MATCH_TIMEOUT`, or the app's `Regexp.timeout` when that is shorter and set before the
  guard is declared) unless it already has a timeout of its own, so one hostile line can't hold a pattern that
  backtracks (a backreference is the usual cause) for longer than that. The limit is per pattern and per line, not per
  call. A pattern that runs out of time makes the guard fire: the call goes to the LLM, and a warning names the guard,
  never the line. Your own Regexp is not changed.
- **`known:` for `unknown_keys`** is an Array or Set of names, or a Hash (the guard uses the keys). A key matches as a
  String, so `:total` and `"total"` are one name. A key that isn't a Symbol or String is unknown.
- **`allowed:`** is a non-empty Array (matched with `==`), Set (matched with `eql?`), or Range (matched with `cover?`).
  A missing input and `nil` violate it unless `nil` is allowed.
- **`unexpected_type`** takes one or more Classes or Modules. `nil` is unexpected unless `NilClass` is listed.

```ruby
squish_when Guards.unknown_keys(:payload, known: FIELDS)           # a field the code has never seen
squish_when Guards.violates(:country, allowed: HARDENED_COUNTRIES) # outside the cases the code handles
squish_when Guards.violates(:amount, allowed: 0..10_000)           # outside a range it was tested on
squish_when Guards.unexpected_type(:amount, Integer, Float)        # not the kind of value the code assumes
```

Each is checked when you declare it (the input's name, and its patterns, names, values or types), and
`Squishling.verify` checks that the input is one the method takes. For any other check (a size limit, a comparison
between two inputs), write a block or callable: it is a guard too. A guard of your own is any object that responds to
`call`, and a Proc or block runs against the instance, as `squish_when` always has.

Pass the patterns, names or values your hardened path reads from, so the guard and the parser can't drift apart: a line
the parser doesn't recognize is a line the guard sends to the LLM. A guard reads them when it is declared, so entries
added to the table later aren't seen.

```ruby
LINE = { number: /\AInvoice # *(?<value>\S+)/, total: /\ATotal: *(?<value>[\d,.]+)/ }.freeze

squish_when Guards.unrecognized_lines(:document, known: LINE)   # the same constant the parser reads from
```

`unrecognized_lines` matches each line on its own, so it can't mirror a parser pattern that spans several lines.

### Which guards apply

- Guards in a class run in declaration order, and the first truthy one routes the call to the LLM. One that raises
  propagates unwrapped, like any of your own code.
- Within one class declarations stack: two `squish_when` lines both apply.
- Across classes, the nearest class that declares any guard replaces its parent's whole set. `squish_when false`
  clears it, in that class and for its subclasses.
- Per method, `when:` takes one guard, an Array of them, or `false`, and replaces the class's guards for that method:

  ```ruby
  squish :call, when: [Guards.unrecognized_lines(:document, known: KNOWN), ->(vendor:, **) { vendor != "acme" }]
  squish :call, when: false    # no guards for this method, whatever the class declares
  ```

The debug log says which guard sent a call to the LLM, and never the input:
`InvoiceParser#call -> LLM (guard: unrecognized_lines :document)`. A block is named by where it was written.

A guarded call is routed like any `squish_when` call, so [apprentice mode](apprentice.md) starts no shadow run for it.
Guards check the *input* before the hardened path runs; the schema (and `squish_validate`) check what it returns
afterwards.

## Entry points

Squish methods other than `call` with `squish`, optionally overriding the class-level settings per method:

```ruby
class TicketTriager
  include Squishling

  squish_context :customer_tier, :product   # instance state sent alongside the arguments

  squish :triage, purpose: "Assign a priority and team.", model: "claude-haiku-4-5" do
    string :priority, enum: %w[low med high]
    string :team
  end

  def initialize(customer_tier:, product:, db:)
    @customer_tier, @product, @db = customer_tier, product, db
  end

  def triage(ticket_text) = raise NotImplementedError
end
```

`squish` accepts:

- `purpose:` (replaces the class's)
- `append_to_purpose:` (added to the class's, see [Appending to the purpose](#appending-to-the-purpose))
- `output_schema:` (or a schema block)
- `model:` or `escalation:`, `provider:`, `params:` (generation params), and `cache:` (prompt caching); see [Configuration](configuration.md)
- `harness:` (see [Harnesses](harnesses.md), including your own)
- `max_total_output_tokens:` and `max_total_input_tokens:` (see [Capping a call's cost](failures.md#capping-a-calls-cost-token-budgets))
- `when:`, a guard, an Array of guards, or `false` (see [Guarding a hardened path](#guarding-a-hardened-path))
- `validate:` and `fallback:` (see [Failure handling](failures.md))
- `sanitize:` (see [Sanitizing inputs](inputs.md#sanitizing-inputs)), `apprentice_mode:` (see
  [Apprentice mode](apprentice.md)), `call_id:` (see
  [Declaring the call id](outer-loop-agents.md#declaring-the-call-id)), and `squawk:`/`squawk_on:` (see
  [Measuring token spend](measuring-tokens.md))

`squish` can come before or after the method's `def`.

## Handing off to the LLM with `squish!`

Call `squish!` inside a squished method to hand *this call* to the LLM yourself: for example, when the Ruby
parser fails on an input it wasn't written for. (Often you don't need to: an error named with [`squish_rescue`](#rescuing-declared-errors-with-squish_rescue), or a
return rejected under [`both_paths`](failures.md#when-the-hardened-path-fails), is handed off for you. Reach for `squish!`
to choose the context, or the model, for one specific failure. A `squish!` in your own `rescue` runs first, and the
call isn't handed off twice.) It sends the call's arguments, as any LLM call would, and returns the
typed result (`squished?` is `true`, or `false` if the declared `squish_fallback` supplied it). Return that result
from the method. If the method returns something else instead (the result reshaped, or a value of its own), that value
is validated against the schema like any return, and under [`both_paths`](failures.md#when-the-hardened-path-fails) the
field rules and `squish_validate` judge it too, raising `InvalidOutputError` on a rejection rather than handing off
again.

```ruby
class InvoiceParser
  include Squishling

  purpose "Extract invoice fields from the client's raw data."
  append_to_purpose "Here is the Ruby that parses well-formed invoices, for context on the logic and goals:",
                      self
  output_schema do
    string :invoice_number
    number :total
  end

  def call(client_name:, data:)
    parsed = AcmeParser.parse(data)
    result(invoice_number: parsed.id, total: parsed.sum)
  rescue AcmeParser::ParseError => e
    squish!(append_to_purpose: "The Ruby parser above failed on this input; the error is in the context.",
            context: { parse_error: e })
  end
end
```

`squish!` takes these overrides, all optional and all for this call only:

| Option | Effect |
|---|---|
| `context:` | A Hash sent under `"context"` with any `squish_context` values (a same-named key wins). Exceptions are sent as `{ "class", "message" }`, never their backtrace. |
| `append_to_purpose:` | Added to the declared sections; `false` (alone or first in an Array) drops them for this call |
| `purpose:` | Replaces the purpose |
| `model:` or `escalation:`, `provider:`, `params:` | E.g. send this call to a stronger model, or a whole [escalation](configuration.md#models-and-escalation), when the hardened path fails. A `provider:` needs a `model:` or `escalation:`; `params:` merge key by key over the declared ones. |
| `cache:` | Replaces the declared [prompt caching](configuration.md#prompt-caching) setting (`:system`, `true`, a Hash); `false` turns it off for this call |
| `harness:` | Replaces the declared [harness](harnesses.md), e.g. `harness: :judged_squishsum` to double-check a hand-off |
| `max_total_output_tokens:`, `max_total_input_tokens:` | Cap what this call may spend, e.g. a tighter budget for a hand-off; `false` lifts a declared cap. See [Capping a call's cost](failures.md#capping-a-calls-cost-token-budgets). |

- **The output schema can't be overridden.** The call still returns the method's result type.
- **Failures** go through the normal LLM path: a declared `squish_fallback` is used, otherwise
  `InvalidOutputError` or `LLMError` is raised. When you call `squish!` from a `rescue`, Ruby sets the
  rescued error as the `cause` of whatever is raised, so you can rescue the LLM failure and raise your own:

  ```ruby
  rescue AcmeParser::ParseError => e
    begin
      squish!(context: { parse_error: e })
    rescue Squishling::InvalidOutputError, Squishling::LLMError
      raise InvoiceUnreadable, "neither the hardened path nor the LLM could parse invoice #{client_name}"
    end
  ```

- It works anywhere beneath a squished method on the same object: in the method itself, in a helper it calls,
  or in a parent implementation reached through `super`. Calling it anywhere else, or from a `squish_fallback`
  (which would loop), raises `Squishling::Error`.

## Rescuing declared errors with `squish_rescue`

To hand a call to the LLM whenever the implementation raises a known error, declare the error once on the class. You do not
write a `rescue` in each method:

```ruby
class InvoiceParser
  include Squishling

  purpose "Extract the invoice fields from the vendor's document."
  append_to_purpose "The Ruby parser that handles well-formed invoices:", self
  output_schema do
    string :invoice_number
    number :total
  end
  squish_rescue VendorFormats::ParseError,
                append_to_purpose: "The parser failed on this document; the error is in the context."

  def call(vendor:, document:)
    invoice = VendorFormats.fetch(vendor).parse(document)
    result(invoice_number: invoice.number, total: invoice.total)
  end
end
```

A declared error acts as `rescue ParseError => e; squish!(..., context: { error: e })` in every squished method of
the class, `call` and the methods you declare with `squish`. The error reaches the LLM as context, as its class and
message, whatever raised it, so a broad declaration such as `StandardError` can send the text of a library's error
(a database key value, a URL with a token). Declare the narrow error classes of your own code. A call that raises
no declared error stays on the hardened path, and any other error propagates.

`squish_rescue` accepts:

- One or more exception classes, as positional arguments. A subclass of a declared class matches.
- `as:`, the name of the context key for the error (`:error` by default). It replaces a `squish_context` name
  spelled the same.
- The other options of [`squish!`](#handing-off-to-the-llm-with-squish) (`append_to_purpose:`, `context:`, `model:`,
  `escalation:`, `params:`, and so on), checked when you declare it.

Rules:

- **Only the hardened path is rescued.** An error from `squish_when`, from the LLM path, or from `squish_fallback` of the
  same call is never rescued, so a fallback cannot loop. (A call to another squished object is its own call: if its
  `squish_fallback` raises a declared error, the enclosing call's implementation raised it, and the enclosing call rescues
  it.) If the LLM also fails, the error it raises has the declared error as its
  `cause`, and `squish_fallback` decides what to return, as for `squish!`. Once the body has called `squish!`, the
  declared rescues are off for the rest of that call: a declared error the body raises afterward propagates.
- **The first declaration that matches is used, as in a `rescue` list.** Declare a narrow error before a broad one.
  A subclass's declarations are tried before its parent's.
- **Declare `StandardError` classes.** Anything else raises a `ConfigurationError` at declaration: `Exception`,
  `SystemExit`, `Interrupt`, a module, or no class at all. `NotImplementedError` is rejected too, because it
  already sends a call to the LLM.
- **Squishling's own errors are never rescued.** A declared `StandardError` does not catch a `ConfigurationError`,
  or an `InvalidOutputError` or `LLMError` from a squished call to another object. Declaring one of these classes
  raises a `ConfigurationError`. The errors that `squishling/testing` raises are never rescued either, so an
  unscripted request cannot pass a test.
- **A `rescue` in the method body runs first.** A `squish!` call there works as before.

## Appending to the purpose

`append_to_purpose` adds sections to the system prompt after the purpose. It takes items, an Array of
them, or a block (treated as a Proc item). Each item is one of:

| Item | Sent as |
|---|---|
| a String | itself |
| a class or module (`self` inside a class body is that class) | its Ruby source, including bodies that reopen it in other files (see the limits below) |
| a method (`instance_method(:call)`, `AcmeParser.method(:parse)`) | that method's source |
| a Proc | evaluated against the instance on each call; it can return any of the above, an Array of them, or `nil`/`false` to add nothing (`-> { strict? && "Be strict." }`) |

```ruby
class InvoiceParser
  include Squishling

  append_to_purpose "The Ruby that parses well-formed invoices:", self, AcmeParser
  append_to_purpose -> { "This client's invoices are in #{currency}." }

  squish :summarize, append_to_purpose: false do   # no appendices for this method
    string :summary
  end
end
```

The same option goes in the class-wide call: `squishling append_to_purpose: ["...", self]`.

Sections are added down the chain: class, then subclass, then `squish :name, append_to_purpose:`, then
`squish!(append_to_purpose:)`. `false` drops everything declared above it, so `[false, "Only this."]`
replaces it.

Source is read with Ruby's own parser (Prism) the first time it's needed and cached. Some limits:

- A class's source is every `class`/`module` body that defines one of its methods, plus the one where its
  constant is first assigned (including `Parser = Class.new do ... end`). A body that reopens the class
  without defining a method isn't included.
- A class without a constant (built with `Class.new` and never assigned, nested in an anonymous module, or given
  a temporary name) is sent method by method: each of its own `def`s, without the code around them.
- A class built from a `Struct.new`/`Data.define` block (`Point = Struct.new(:x) do ... end`) isn't found; reopen
  it with `class Point` or append its methods individually.
- Only `def`s count. Methods made with `define_method` or `attr_*` aren't shown, and a method item made that way
  raises `ConfigurationError`, as does code with no source file, such as code generated by `eval`.

**Appended source is sent to your provider.** Don't append classes that hold secrets in constants.

## What the LLM sees

- **System prompt:** your purpose (a String, or a Proc evaluated against the instance), then any
  `append_to_purpose` sections, then a short note describing the input format.
- **User message:** JSON with the method's arguments, mapped to their parameter names. Any
  `squish_context` values, and a `squish!` call's `context:`, go under `"context"`:

```json
{ "arguments": { "ticket_text": "API is down!" },
  "context":   { "customer_tier": "enterprise", "product": "API" } }
```

- **Squishsum harnesses:** both samples get exactly this input, and a [judge](harnesses.md#the-judge) gets
  the same purpose and input plus both samples' outputs.
- **Retries and escalation:** another attempt of the same step gets the validation errors in the same conversation. A
  later [escalation](configuration.md#models-and-escalation) step, which may be a different provider (say, local
  Ollama, then hosted Anthropic Claude), gets the same JSON plus the previous model's rejected output and the
  errors, including any messages your [`squish_validate`](failures.md#output-checks-squish_validate) check
  returned. The rejected output is model-generated and is truncated to 4,000 characters; set
  `forward_rejected: false` on a step to start it from the original input only, without the rejected output or
  its errors. Don't put data in those messages that you wouldn't send as an argument.

Arguments and context are converted to JSON before they are sent. A `Struct`, `Data`, or `OpenStruct` goes as an
object of its members (its `to_h`, which must return a Hash, is the hook: a `to_json` on these types is not consulted,
and the class name is not sent), a `Set` as an array, and Hashes and Arrays are walked
recursively. An exception goes as its class and message. A value that contains itself raises a `ConfigurationError`.
All members are sent, so pass a Hash or define `to_squishling` (or `to_h`) to leave a field out. An input nested about
100 levels deep (JSON's own limit) raises `InputRejectedError`.

`nil`, booleans, Strings, Symbols, numbers, `Time`, `Date`, and `URI` go as they are, and a file (an upload, a blob, a
`File`, a `Pathname`; see [Inputs](inputs.md)) is read. Any other object (a `Range`, a plain object, an ActiveRecord model) raises a `ConfigurationError` that names its class, before any
request: serializing it with `as_json` or `to_json` would send every attribute, and an easy mistake would leak them.
Pass a Hash instead, or define `to_squishling` on the class to return what the model should see; its return value (a
Hash, a Struct, or anything else listed here) is converted the same way. `to_squishling` is checked first, before
anything is guessed about the object and for any class but a `String` (a String subclass is sent as its own text),
including a `Struct`, `Data`, exception, or `Hash`/`Array` subclass (where it is how you leave a field out), so a presenter that also answers `download` or `content_type` is sent
as what `to_squishling` returns and is never read as a [file](inputs.md). Without it, a `Struct`, `Data`, `OpenStruct`,
or Hash subclass is sent as its members, and an `OpenStruct` is never read as a file.

```ruby
class Receipt
  def to_squishling = { total: total, currency: currency } # leaves out customer_email
end
```

`squish_context` names are read from a method of that name if there is one, otherwise from the instance
variable. Only context you name is sent. Instance variables are never dumped wholesale, so API clients,
database connections, and secrets stay out of the prompt.
