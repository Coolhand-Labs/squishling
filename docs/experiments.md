# Experiments: test a challenger against your champion

You have a squished method that works, and a hunch. Maybe Haiku is enough, the judge pays for itself, new field
descriptions fix the gender codes, or the method should squish more of its calls. An **experiment** tests that hunch
on real traffic for a set window. It has two arms, and each call is served by one of them:

- the **champion**: the method as declared
- the **challenger**: the method with one thing changed

Squishling assigns each call to an arm, tags everything it reports with that arm, and runs the test until its end
date. Your [outer-loop agent](outer-loop-agents.md) (such as [Coolhand](coolhand.md)) judges the result from the
feedback and other signals it collects for each arm. If the challenger wins, you make its change part of the method
and it becomes the new champion. Both arms return the method's one result type, validated the same way, so callers
can't tell which arm served them.

```ruby
class TicketTriage
  include Squishling

  squishling model: "claude-sonnet-5-5"
  purpose "Triage a support ticket."
  output_schema do
    string :priority, enum: %w[low medium high]
    string :team
  end

  squish_experiment :haiku_is_enough do
    hypothesis "Haiku triages as well as Sonnet, for less", lowers: :cost, holds: [:feedback, :failures]
    window starts_at: "2026-12-01", ends_at: "2026-12-21"
    split_by :account_id                              # one account always gets the same arm
    challenger traffic_percent: 20, model: "claude-haiku-4-5"
  end
end
```

From December 1 to December 21, 20% of accounts are triaged by Haiku and 80% by the champion. Every request and
report of those calls is tagged `experiment: "TicketTriage#call/haiku_is_enough"` and `arm: :challenger` (or
`:champion`).

An experiment has exactly one challenger. Keep it small: change one thing, and run one experiment per method at a
time, so the result tells you what to change. To compare two candidates, run one experiment, crown its winner, then
challenge the new champion with the next.

## Experiments and apprentice mode

Experiments and [apprentice mode](apprentice.md) answer different questions, so they sit side by side. A method may
use one or the other, never both. Together they form a sequence:

1. An apprentice measures a model in secret.
2. An experiment puts it in front of users as a challenger.
3. The winner becomes the champion.

| | Apprentice mode | Experiment |
|---|---|---|
| Who sees the answer | Nobody. The implementation answers every call, and the LLM runs in its shadow | Real users, on the calls assigned to the challenger |
| What judges it | Agreement with your implementation | Each arm's own feedback, collected by the outer-loop agent |
| Risk to callers | None | The challenger serves real traffic, so keep its `traffic_percent:` small at first |
| Use it to | Measure a model before it answers anything | Choose between a champion and a challenger that are each good enough to serve |

## Declaring it

`squish_experiment name, on: method_name, goal: "..." do ... end` goes in the class body. `on:` names the squished
method it tests. You may leave it out only when the class has exactly one squished method. `goal:` is optional (see
[The goal](#the-goal)). A subclass inherits its parent's experiments.

| Inside the block | Meaning |
|---|---|
| `hypothesis "text", lowers:, raises:, holds:` | What you believe, and the signals that decide it (see [Hypotheses](#hypotheses)). Required |
| `window starts_at:, ends_at:, squawk_on_end:` | The window. `ends_at:` is required and `starts_at:` is optional (default: now). Each is a `Time`, a `Date`, or a date String. A String is read in `Time.zone` under Rails, and otherwise in UTC unless it names an offset |
| `split_by :input` or `split_by ->(**inputs) { … }` | The unit of assignment: an input's name, or a Proc given the inputs. Default: each call is its own unit |
| `challenger traffic_percent:, **changes` | The challenger, declared exactly once. `traffic_percent:` is the share of units it gets (above 0, below 100), and the champion gets the rest. An optional block holds an [`output_schema_override`](#redeclaring-fields-output_schema_override) |

A mistake in the block raises `ConfigurationError` when the class loads: a missing part, two challengers, a
`traffic_percent:` out of range, a key the challenger can't change, or a signal named twice. So does a `goal:` that
isn't a String, is blank, isn't valid text, or is over 2,000 characters.
[`Squishling.verify`](verifying.md) checks the rest before any call (see [Verifying](#verifying)).

The experiment's **key** is `"Class#method/name"` (`"Billing::TicketTriage#call!/haiku_is_enough"`), the name the
outer-loop agent knows it by. A name is letters, digits, and underscores. Squishling takes any method; what an
outer-loop agent can send is up to the agent. Coolhand, for one, takes keys that start with a letter or digit, use only
letters, digits, and `_.:#/?!-`, and have at most 255 characters: an experiment on an operator method (`+`, `[]`) or an
anonymous class still runs, but the [Coolhand agent](coolhand.md#experiments) logs a warning once and doesn't tag its
logs or send its registration, exposures, or ending (a revert's feedback still goes on the challenger's request).

`traffic_percent:` is a share of **units**. Without `split_by`, each call is a unit, so it is a share of calls. With
`split_by :vendor_id`, it is a share of vendors. All of a vendor's calls go to one arm, so the share of calls can
differ: a vendor that sends half your traffic sends all of it to the same arm.

### What the challenger can change

The challenger is a `squish!` you declare in advance, plus the keys that change which code runs:

| Key | Changes |
|---|---|
| `model:` / `escalation:` / `provider:` | The model or escalation path |
| `adapter:` | The [adapter](adapters.md), with `model:` (for an escalation, put `adapter:` on each step) |
| `params:` | Temperature, reasoning effort, … (merged over the method's) |
| `harness:` | `:squishsum`, a judge, your own [harness](harnesses.md) |
| `purpose:` / `append_to_purpose:` | The prompt |
| `cache:` | Prompt-caching scope |
| `max_total_output_tokens:` / `max_total_input_tokens:` | The token budget |
| `failure_context:` | Whether the LLM is told why the hardened path failed it (see [below](#testing-the-failure-context-failure_context)) |
| `squish:` | Whether a call is squished (see [Changing which code runs](#changing-which-code-runs)) |
| `implementation:` | Which method runs when a call isn't squished |
| `revert_on:` | Which of your own errors send the challenger's call to the champion (see [When the challenger fails](#when-the-challenger-fails)) |
| `output_schema_override` (in the block) | A field's rules: its description, enum, format, range, or `validate:` (see [below](#redeclaring-fields-output_schema_override)) |
| `arguments:` | Named arguments' values, before the request is built (see [below](#transforming-an-argument-arguments)) |

The challenger **cannot** change a field's type, add or remove a field, or change `squish_validate`,
`squish_fallback`, `squish_when`, `squawk`, `call_id:`, or the sanitizers. These are the method's contract, and both
arms must meet the same one.

### Testing the failure context: `failure_context:`

When the hardened path fails a call (a return `both_paths` rejects, or a built-in guard that routes it), the LLM is
[told why](failures.md#what-the-llm-is-told-about-the-failure-squish_failure_context): the draft and what was wrong
with it. Whether that helps is a question about your data, so the challenger can turn it off, or on:

```ruby
class ClaimsParser
  include Squishling

  squish_validate(both_paths: true) { |result, **| ClaimRules.problems(result) }

  squish_experiment :without_draft do
    hypothesis "The draft misleads more than it helps", raises: :feedback
    window ends_at: "2999-01-01"
    challenger traffic_percent: 10, failure_context: false
  end
end
```

`failure_context:` is `true` or `false`, and anything else raises `ConfigurationError` naming the key. It beats the
class's `squish_failure_context` and `config.failure_context` for the challenger's calls only; the champion keeps doing
what they say. It covers every call the challenger's arm sends to the LLM because its hardened path failed, including
what the challenger's own `implementation:` returns. Only whether it is sent is the treatment: how much (`config.failure_context_max_result_chars`,
`config.failure_context_max_messages`) stays the configuration's, for both arms.

The setting is part of the challenger's fingerprint and its `changed`/`settings` summary like any other. A call is an
exposure only when it had a failure to tell and the setting changed what was sent: a call the hardened path answers, one
`squish!` sends, and one a `squish_when` block routes carry no failure context on either arm, so they are the same on
both and aren't reported. A `squish!` that replaces the challenger's other settings still makes the arms the same, for
the same reason, but a challenger that changes only `failure_context:` is never made the same by one.

### Redeclaring fields: `output_schema_override`

To test a field's rules, give the challenger a block with an `output_schema_override`, and redeclare each field you
change with the same schema DSL as `output_schema`:

```ruby
challenger traffic_percent: 50 do
  output_schema_override do
    string :patient_name,   description: "First Last order, even if the source writes it as HL7's LAST^FIRST."
    string :patient_gender, enum: %w[male female trans unknown not_recorded],
                            description: "\"unknown\" for any code you don't recognize, including HL7's bare O / U / A / N."
  end
end
```

- Each declaration replaces that field's rules on the challenger: its `description:`, `enum:`, `format:`, ranges
  (`minimum:`, `maxLength:`, …), and `validate:`. The model is sent them, and its output is checked against them. An
  `implementation:`'s output is checked against the redeclared schema rules too, though not `validate:`, which (as
  everywhere) [runs only on model output](schemas.md#rules-for-one-field-validate). The method's own implementation,
  when it answers a challenger's call, is still checked against the champion's rules, since it answers as the champion
  would. Fields you don't redeclare keep the champion's rules.
- A definition that fields share (`define(:level)`, used with `of: :level`) can be declared again in the block too. It
  applies to the fields you redeclare with it; the others keep the champion's definition.
- A redeclared field takes the challenger's declaration whole, so a champion `validate:` rule on it doesn't carry
  over unless you declare it again.
- To crown the challenger, copy each declaration over the field's in `output_schema`. If fields you didn't redeclare
  still use a definition you changed, give the changed one a new name there, or it changes them too.

The block takes only `output_schema_override`. Every other change is a keyword on the `challenger` line.

### Transforming an argument: `arguments:`

Every other key changes how the call is made, after the caller has already built its arguments. `arguments:` changes
one named argument's *value* instead, before the request is built — for testing how an argument was derived, not how
the model is called. Give it a Hash of argument name => Proc: each Proc gets the argument's current value and the
full inputs (`instance_exec`'d on the receiver, like a field's `validate:` rule), and its return replaces that
argument's value, only on a call the challenger actually serves. The champion, and a reverted challenger's own retry
on the champion, always see the original value. A transform runs only when the caller passed that argument; a call
that left it out sends the champion's own request on either arm, and isn't reported as an exposure.

```ruby
squish_experiment :stripped_html do
  hypothesis "Markdown-preserving extraction reads pricing tables as well as flat text, for less", lowers: :cost
  window ends_at: "2027-01-23"
  challenger traffic_percent: 50, arguments: { pricing_page: ->(value, **inputs) { Markdownify.convert(value) } }
end
```

Both arms still answer the same question with the same output type — only how `pricing_page:`'s value was built
differs, the same way `params:`/`harness:` already vary how the call is made rather than what it asks.

The transform runs last, right before the request is built, so everything else that reads an argument's value —
`validate:` rules, `squish_validate`, the sanitizers, `include_when:`, and what reaches the model and squawk — sees
the challenger's transformed value on the challenger's calls. `split_by`, `squish_when`, and `call_id:` run earlier,
as part of routing the call, so they always see the original value, on either arm.

An `arguments:` key naming an argument the method doesn't have raises `ConfigurationError`, when the class loads (or,
when the method is declared after the experiment, in [`Squishling.verify`](#verifying)) — the same as a bad
`split_by`. That name check can't run on a pure LLM method, which takes any keyword as an input; a transform's own
shape (its `instance_exec(value, **inputs, &transform)` calling convention, like a field's `validate:` rule) is
always checked, even then.

An exception the transform itself raises is your own code's: it propagates like any other error on the challenger's
call, reverting to the champion only when it's one of the challenger's `revert_on:` (or a Squishling error worth a
retry) — the same as an error from `squish!`'s own overrides.

A transform gets a copy of the inputs, so changing its value in place (`value.upcase!`, `value << "x"`) can't change
the caller's own argument, another transform's input, or what the champion sees after a revert. The copy covers Hashes,
Arrays, Sets, and Strings, all the way down (the same copy an [apprentice](apprentice.md) takes of a call's inputs);
any other object (a model, a `Struct`) isn't copied and is shared, so a transform must not change one in place — return
a new value instead.

A transformed value the input pipeline refuses — a [sanitizer](inputs.md) rejecting it (`InputRejectedError`), an
object that isn't plain data, or a value nested too deeply — is the experiment's failure, not the call's: the challenger
reverts to the champion, which answers with the original value, and the exposure reports the refusal as `reverted`. That
only holds when the champion's own inputs pass: a refusal the champion would hit too (a bad `squish_context`, a sanitizer
rejecting every value), and any other `ConfigurationError`, still raise. To tell the two apart, a refused transform
runs your sanitizers once more over the champion's original inputs before the champion answers, so a sanitizer that
audits or counts sees that extra pass on such a call.

#### Why field types are frozen

A redeclared field must keep its **name and type**, and the challenger can't add or remove fields. Squishling
refuses anything else, when the class loads (or, when the schema is declared after the experiment, in
[`Squishling.verify`](#verifying)):

```
Triage#call output_schema_override: priority must keep its type in the output schema
(a challenger changes a field's rules, never its type)
```

The reason is the gem's core promise: **every path of a squished method returns the same result type.** The caller
doesn't know, and shouldn't need to know, which arm answered:

- **Your code keeps working on either arm.** Both arms return the same typed result class, with the same
  accessors. A `string :priority` that became an `integer` on the challenger would break `result.priority.upcase` for
  20% of your users, the way a database migration applied to only some rows would.
- **The comparison stays fair.** An experiment is only meaningful if both arms answer the same question. Changing
  what the answer *is* (a new field, a different type) is a different method, not a challenger.
- **Crowning stays a copy-paste.** When the challenger wins, its declarations replace the champion's and nothing
  downstream changes.

Rules are different: a tighter `enum:`, a `format:`, or a better `description:` changes which values the model may
give, not what kind of value it is. A new enum value (`not_recorded` above) is still a String, but code that matches
on the old values should be ready for it before the challenger serves real users.

To change a type or the set of fields, change the method itself: add the field (as `optional`, so the old path can
leave it empty), deploy, then run an experiment on the rules that fill it.

## Changing which code runs

A squished method answers a call in one of two ways. Either the call is **squished** (sent straight to the model), or
the method's **implementation** runs. An implementation is whatever your method does: it can call `squish!`, be
rescued by `squish_rescue`, or call another LLM itself. So these keys talk about squishing and implementations, never
"Ruby" or "the LLM":

| Key | The challenger |
|---|---|
| `squish: true` | squishes every call, whatever `squish_when` says |
| `squish: false` | runs the implementation for every call, whatever `squish_when` says |
| `squish: ->(**inputs) { ... }` | decides with this rule instead of the class's `squish_when` (evaluated against the instance). It runs on both arms' calls, to tell which calls differ, so an exception in it fails the call on either arm, like one in `squish_when` |
| `implementation: :name` | runs this instance method instead of the declared one when a call isn't squished. It is called with the same arguments and block, and its result is validated and typed the same way. `squish!` and `squish_rescue` work inside it |

`squish:` and `implementation:` combine. "Run the new customs parser on every call" is
`squish: false, implementation: :customs_from_form`.

```ruby
class CarrierWebhook
  include Squishling
  # purpose, output_schema …
  squish_when { |carrier:, **| !%w[ups fedex dhl].include?(carrier) }

  squish_experiment :squish_dhl do
    hypothesis "The model handles DHL as well as the DHL parser", holds: [:feedback, :failures]
    window ends_at: "2027-01-01"
    split_by :shipper_id
    challenger traffic_percent: 20, squish: ->(carrier:, **) { !%w[ups fedex].include?(carrier) }
  end

  def call(carrier:, payload:)
    CarrierParsers.fetch(carrier).parse(payload)
  end
end
```

## When the challenger fails

If the challenger can't produce a result, the call runs again on the champion, and the caller gets the champion's
answer. The challenger is never what makes a call fail. This is the experiment's only safety net: Squishling keeps no
counts, so it can't stop an arm on its own. To stop an experiment everywhere, set
`config.experiments_enabled = false` or deploy a smaller `traffic_percent:`.

### The order of the escape routes

The challenger's call can end in an error in three places: its implementation, its squished run, or a
`squish!`/`squish_rescue` hand-off from its implementation. Squishling tries the escape routes in this order:

1. **`squish_rescue` first.** It is part of the method's declaration, which both arms share. An error it declares is
   handed to the model on the challenger's settings, as it would be on the champion's.
2. **Then the champion.** The challenger's call reverts to the champion if it ends in either of these:
   - a Squishling error worth retrying: `InvalidOutputError` (including `BudgetExhaustedError` and
     `DisagreementError`) or `LLMError` (including `RateLimitError`)
   - one of your own exceptions that the challenger's `revert_on:` names
   - the input pipeline's refusal of the challenger's own transformed arguments, when the champion's original inputs
     pass it (see [Transforming an argument](#transforming-an-argument-arguments))
3. **Then raise.** Anything else propagates:
   - a `ConfigurationError` (`RequestRejectedError` included), because a setup mistake must surface (the one
     exception is the refused transform above)
   - an `InputRejectedError`, because both arms have the same sanitizers and the champion would refuse the input too
     (again, unless only the challenger's transformed arguments were refused)
   - one of your own exceptions that `revert_on:` doesn't name, because a bug must reach your error tracker
4. **`squish_fallback` last, and only for the champion.** A challenger that answers the call differently never runs
   it. The champion starts from the beginning, with a token budget of its own. If it fails too, `squish_fallback` gets
   the champion's error, as it would without the experiment. A call the two arms would answer the same way (see
   [Assignment](#assignment)) isn't the experiment's at all, so it is served as usual, `squish_fallback` included.

```ruby
class UpsTracking
  include Squishling
  # purpose, output_schema …
  squish_rescue UpsParser::ParseError                 # (1) on either arm: the model reads what UpsParser can't
  squish_fallback { |error, **| Shipment.unknown }    # (4) only when the champion fails too

  squish_experiment :streaming_parser do
    hypothesis "The streaming parser is faster and fails no more often", lowers: :latency, holds: :failures
    window starts_at: "2026-12-01", ends_at: "2026-12-08"
    challenger traffic_percent: 10, implementation: :call_streaming,
      revert_on: [UpsStreamingParser::ParseError] # (2) the new parser's own errors: serve the champion
  end

  def call(payload:) = UpsParser.parse(payload)

  private

  def call_streaming(payload:) = UpsStreamingParser.parse(payload)
end
```

| `call_streaming` … | Route | The caller gets |
|---|---|---|
| returns | none | the streaming parser's answer |
| raises `UpsParser::ParseError` (it reuses part of the old parser) | 1: `squish_rescue` hands it to the model | the model's answer, still on the challenger |
| … and the model's answer is invalid on every attempt | 2: `InvalidOutputError` reverts | the champion's answer |
| raises `UpsStreamingParser::ParseError` | 2: named in `revert_on:` | the champion's answer |
| raises `NoMethodError` (a bug) | 3: not named | the `NoMethodError` |
| reverts, and the champion fails as well | 4: `squish_fallback` | `Shipment.unknown` |

To send everything the challenger raises to the champion, say so with `revert_on: [StandardError]`. The class
then shows that this experiment hides the challenger's errors. Each one is still logged as a warning (by class) and
reported on the exposure, so it isn't silent. Only `StandardError` classes can be named, a `Squishling::Error` never
reverts this way, and `squish_rescue` still comes first.

A revert runs the champion from the start. Anything the challenger did before it failed (a database write, an email)
has already happened, and the champion may do it again.

This keeps `squish_fallback` the call's only fallback. A revert is part of choosing an arm, not a second rescue path,
which is why it has its own name: `fallback` in an exposure's facts means `squish_fallback` answered, `reverted`
means the champion answered for a failed challenger. The champion's attempts are tagged `arm: :champion, rescued: true` in `squawk`, and they share the
call's `call_id` and its request numbering.

### A revert is a loss for the challenger

The exposure stays the challenger's, reported with `reverted: true` and the error that caused it (its class, and its
message when it is a Squishling error). The outer-loop agent counts it as a loss for the challenger. The
[Coolhand outer-loop agent](coolhand.md) also sends it as `dislike` feedback on the challenger's last request, the
way it sends rejected output. A challenger that keeps reverting shows up as the failure it is. The caller saw the champion's answer, so the call says nothing
good or bad about the champion.

The message is sent under the same rules as rejection feedback:

- A Squishling error's message never carries the model's output. The one documented exception is a model-chosen key
  name.
- One of your own exceptions reaches the agent only when `revert_on:` names it, and only as its class name (for
  example `Net::ReadTimeout`): its message can carry anything your code or a library put in it, so it never leaves.
- `config.coolhand_rejection_feedback = false` stops the Coolhand agent sending these messages, both as feedback and
  in the exposure it sends Coolhand. Other outer-loop agents get the message whatever it says.

### An explicit `squish!` argument wins

The challenger's settings apply over the method's declaration, and a `squish!` call's own arguments apply over both.
So a challenger's `model:` on a method whose code calls `squish!(model: "claude-opus-5-5")` doesn't change those
calls. The two arms send the same request, so the call isn't counted as an exposure. Squishling logs a warning once
per process the first time it happens, so an experiment that tests nothing doesn't go unnoticed.

## Hypotheses

A hypothesis is what you believe, in words and in signals. The text is the sentence you would write in the PR. The
keywords tell the outer-loop agent how to decide it:

| Keyword | Means the challenger |
|---|---|
| `lowers:` | brings these signals down |
| `raises:` | brings these signals up |
| `holds:` | doesn't make these signals worse |

Each takes a Symbol or an Array of them. A hypothesis needs its text and at least one keyword, and a signal can't
appear under two keywords. Read it aloud:

```ruby
hypothesis "Haiku triages as well as Sonnet, for less", lowers: :cost, holds: [:feedback, :failures]
# "lowers cost, holds feedback and failures"
```

A hypothesis with only `holds:` claims the challenger is as good as the champion. That is the claim you make when you
retire code, or move work onto a cheaper path:

```ruby
hypothesis "The model handles DHL as well as the DHL parser", holds: [:feedback, :failures]
```

Squishling doesn't judge the hypothesis. It sends it to the outer-loop agent, and runs the test until its end date.

### The goal

The hypothesis is what you believe; `goal:` is why the test is worth running: the decision it informs, and what a
wrong call would cost. That is what an advisor needs in order to say whether a result is good enough to act on, and it
is best known by whoever declares the test.

```ruby
squish_experiment :haiku_is_enough,
  goal: "Move triage to Haiku to cut cost; a misrouted ticket costs a day, so only switch if it misroutes no more." do
  hypothesis "Haiku triages as well as Sonnet, for less", lowers: :cost, holds: [:feedback, :failures]
  window ends_at: "2026-12-21"
  challenger traffic_percent: 20, model: "claude-haiku-4-5"
end
```

It is a String of at most 2,000 characters. Squishling only passes it on: the outer-loop agent gets it as the
exposure's `goal`, and the [Coolhand agent](coolhand.md#registration-exposures-and-endings) sends it as `goal` in the
experiment's registration, where Coolhand's experiment advisor judges the test against it. **It is sent to Coolhand,
and from there to Coolhand's advisor LLM, so keep secrets, credentials, and personal data out of it.** An
[apprentice](apprentice.md#stating-the-goal) takes a `goal:` too.

The goal isn't part of the [fingerprint](#fingerprints), so rewording it mid-test doesn't start a new treatment.

### Signals

| Signal | What it is | Who knows it |
|---|---|---|
| `:cost` | tokens per call (input, output, and cache), priced by the model of each request (the agent finds them by `request_ids`) | Squishling, on every exposure |
| `:latency` | milliseconds per call | Squishling |
| `:failures` | requests past the first, reverts to the champion, and `squish_fallback` answers. Every request counts, samples and judges included, so a challenger that samples always makes more than one: don't hold `:failures` across a harness change | Squishling |
| `:squished` | the share of calls the model answered | Squishling |
| `:feedback` | the like/dislike rate (people's, not agents') | the outer-loop agent |
| `:correctness_pass_rate`, `:correctness_score` | how the agent's evals grade the joined requests | the outer-loop agent ([Coolhand](coolhand.md#registration-exposures-and-endings) computes both) |
| any other name (`:reassignments`, `:corrections`) | a signal your outer-loop agent tracks | the outer-loop agent |

Squishling passes names it doesn't compute to the agent as they are, so it can't catch a typo in a custom name. Check
custom names against what your agent records. Coolhand judges the names above; it stores and shows any other name but
doesn't judge it yet, until it has an API for signals your app records.

## What the outer-loop agent receives

The agent is told about each exposure through an optional `experiment(exposure)` method, and about the end of a window
through an optional `experiment_ended(ending)` method (see [Outer-loop agents](outer-loop-agents.md#experiments)):

```ruby
class MyAgent
  def around(call) = yield # call.experiment, call.arm, call.fingerprint on each request

  # Once per exposed call, on either arm, squished or not, once the call is done.
  def experiment(exposure)
    exposure.experiment      # "TicketTriage#call/haiku_is_enough"
    exposure.arm             # :challenger, or :champion
    exposure.fingerprint     # "3f9a1c2b4d5e"
    exposure.hypothesis      # text, lowers, raises, holds
    exposure.goal            # the declared goal:, or nil
    exposure.unit_bucket     # 0-9999: the assignment bucket the call's unit fell in
    exposure.traffic_percent # the challenger's share when the call was assigned
    exposure.call_id         # joins to the call's request_ids, and to feedback the agent collects later
    exposure.facts           # squished, tokens, latency_ms, attempts, fallback, reverted, error, error_message
  end

  # Once per process, after the window has closed.
  def experiment_ended(ending) = ending.ends_at
end
```

`facts` are what Squishling already knows about the call. They aren't a verdict:

- `squished`: whether the model's answer was accepted (`false` when an implementation or `squish_fallback` answered)
- `tokens`: `{ input:, output:, cache_read:, cache_write: }` over every request the call made
- `latency_ms`: how long the call took, in whole milliseconds
- `attempts`: how many requests it made (every request: escalation attempts, samples, and judges)
- `fallback`: whether `squish_fallback` answered
- `reverted`: whether the champion answered because the challenger failed
- `error` and `error_message`: the class of the error that made the challenger revert (else of the error the call
  raised), and, only when `reverted` is true, `error_message`: a Squishling error's message, or just the class name for
  an error of your own that `revert_on:` named

Squishling reports every exposure, including the ones where nothing went wrong, so the agent always has the total to
divide by. Feedback (a user's correction, a reassigned ticket) reaches the agent through its own channels, joined by
`call_id`. An exposure never carries the call's inputs or output, the same rule as `around`'s `Call`, and never the
value of a unit, only its bucket.

`unit_bucket` lets the agent group correlated calls. With `split_by :account_id`, an account's calls are
alike, so treating each call as independent overstates the confidence. Every bucket holds whole units, so grouping by
bucket is sound. `traffic_percent` lets it check the split it observes against the intended one: the challenger has
exactly the buckets below `traffic_percent × 100`.

## Assignment

- **Deterministic.** The arm comes from hashing the experiment and the unit's value into 10,000 buckets. No `rand`
  and no stored state are involved, so every process, retry, and deploy agrees, and the same account always gets the
  same arm. A `split_by` value must be a String, Symbol, or Integer, so it reads the same in every process (a String of
  another encoding, such as UTF-16, is converted to UTF-8 first, so it hashes as the same text; a binary String is
  read as UTF-8). A value that is nil,
  of another type (a Float, an Array, an object), or a String that isn't valid text sends the call to the champion,
  untagged and unreported, with a warning logged once per experiment (once for nil, once for a value that can't be
  used) that names the value's class, never the value. The value comes from your caller's input, so a bad one never
  fails the call. A mistake in the declaration itself
  (`split_by 3`) still raises when the class loads, `Squishling.verify` still reports a name or Proc that doesn't fit
  the method's inputs, and an error your own `split_by` Proc raises propagates, like any of your code.
- **Stable under ramping.** Raising `traffic_percent:` from 10 to 20 only moves units from the champion to the
  challenger. No challenger unit moves back.
- **An exposure is a call the arms would answer differently.** A call that would run the same way on both arms is
  served as usual and isn't reported, so it doesn't dilute the result:
  - Settings (a model, a prompt, a harness, …) differ only when the call reaches the model. With a `squish_when` that
    keeps most calls on the implementation, only the ones that reach the model count. A `squish!` argument that
    replaces everything the challenger changes makes the arms the same. `failure_context:` differs only on a call
    that has a failure to tell, and the arm's setting sends or withholds it differently from the champion's.
  - With `squish:`, Squishling evaluates both the champion's rule and the challenger's, and the call counts when they
    disagree. That costs one extra Proc call per call.
  - With `implementation:`, every call that runs an implementation counts.
- **Once per call.** `squish!`, `squish_rescue`, `super`, and recursion are part of the call the outermost one
  started: they keep its arm, its id, and its exposure.
- **The value isn't shared.** A `split_by` value is hashed and never added to a report, a request, or metadata.
- **The call has an id.** A call under an experiment always has a `call_id` (yours from `with_call_id` or a `call_id:`
  declaration, else a UUID), even when its implementation answers, so its exposure can be joined to feedback.
  `Squishling.with_call_id`'s handle also says which `experiment` and `arm` the call got.

### Trust

Assignment is deterministic and unsalted by design: the bucket is the first 32 bits of `SHA256("key\nunit")`, modulo
10,000, with no secret. So anyone who knows the experiment's key (`"Class#method/name"`, which is in every exposure
and tag) can compute any unit's bucket and arm. Three things follow:

- **Name a unit the caller can't choose.** If a client controls the `split_by` input (or whatever a Proc reads), it
  can pick its arm by trying values until one hashes below `traffic_percent × 100` (the challenger) or above it (the
  champion). Use a server-side id, such as an account or record id you looked up, not a value taken from a request.
- **A caller-supplied call id picks the arm when there is no `split_by`.** Without `split_by`, the unit is the call's
  id, and that is yours from `Squishling.with_call_id` or a `call_id:` declaration. Whoever chooses that id chooses the
  arm. With a `split_by`, the call id has no part in assignment.
- **`unit_bucket` is a pseudonym, not a hiding place.** It is one of only 10,000 values, so many units share each, but
  where the possible units are few and guessable (sequential integer ids) anyone who receives an exposure can hash
  candidates and match them to the bucket; for a large space (emails) a bucket still confirms or narrows a guess.
  Treat exposures like the unit itself: keep them to the people who may see that id.

The model can influence none of this: assignment runs before any request and reads no output. Nothing salts the hash
today.

## Lifecycle

| When | What happens |
|---|---|
| Before `starts_at:` | Everyone gets the champion. Nothing is tagged |
| During the window | Calls are assigned, tagged, and reported to the outer-loop agent |
| After `ends_at:` | Everyone gets the champion. Once per process: a warning is logged, and the agent's `experiment_ended` is told. These run on the first call after the window closed, so an exception the agent raises is logged by class and never raised: the notice can't end a call, and isn't sent again |
| After `ends_at:`, with `squawk_on_end: true` | The squawk hook (and an outer-loop agent's `report`) also gets one report per process: no output, and metadata with `experiment:`, `fingerprint:`, `experiment_ended:` (the end time), and `final: true`. A fleet sends one per process, so dedupe on the experiment and fingerprint. A hook that raises (say, one that assumes `output` is a Hash: it is `nil` here) is logged by class and never fails the call |
| Any time | `config.experiments_enabled = false` sends everyone to the champion |
| Any time | The outer-loop agent says the experiment should stop (its optional [`experiment_running?`](outer-loop-agents.md#stopping-an-experiment-early) returns `false`): everyone gets the champion, untagged and unreported, and a warning is logged once. With the [Coolhand agent](coolhand.md#stopping-an-experiment-early), concluding or cancelling the experiment in Coolhand ends it early. `experiment_running?` is asked on every call's thread, so unlike the end notice, an exception it raises propagates, like any outer-loop agent's |

To crown the challenger, make its change part of the method's declaration and delete the experiment.
`Squishling.verify` warns about an experiment that has ended but is still in the code.

### Fingerprints

The challenger carries a **fingerprint**, a short hash of what it changes and how calls are split. If someone edits
the challenger mid-experiment, its fingerprint changes. The metadata shows the change, so the outer-loop agent can
tell the two treatments apart instead of mixing them. Ramping `traffic_percent:` doesn't change the fingerprint, since
the treatment is the same, and neither does editing the hypothesis or the [goal](#the-goal), which describe the test
rather than change it.

A Proc's behavior can't be hashed, so a `squish:` rule or a `split_by` Proc counts by where it is defined (file and
line). Editing a rule's body without moving it doesn't change the fingerprint. To mark a change to a rule, rename the
experiment.

## Where the arm shows up

| Destination | What it gets |
|---|---|
| Outer-loop agent `Call` (each request) | `experiment`, `arm`, `fingerprint` |
| Outer-loop agent `experiment(exposure)` | One `OuterLoopAgent::Exposure` per exposed call |
| Outer-loop agent `experiment_ended(ending)` | One `OuterLoopAgent::ExperimentEnd` per process, after the window |
| `squawk` metadata | `experiment:`, `arm:`, `fingerprint:`, `rescued:` |
| `CallId::Handle` | `experiment`, `arm` |
| [Coolhand](coolhand.md#experiments) | Tags on each log, the experiment's registration, each exposure, and the loss feedback |

An [apprentice's](apprentice.md#tags) shadow run fills the same `Call` and `squawk` fields, as
`"Class#method:apprentice"` on the `:apprentice` arm, so a third `arm` value can appear beside `:champion` and
`:challenger`.

The hypothesis, the goal, the experiment's name, and the arm never go to the provider.

## Verifying

[`Squishling.verify`](verifying.md) checks each experiment without a request:

- `on:` names a squished method, and is given when the class has more than one
- the method has no other experiment and no `apprentice_mode:`
- `split_by` names an input, or its Proc takes the inputs
- a `squish:` rule takes the inputs, and `squish: false` has Ruby to run (the challenger's `implementation:`, else the method's own)
- an `implementation:` method exists and can be called with what the method is called with
- each `output_schema_override` field exists and keeps its type
- each `arguments:` key names an input the method has, and each transform's shape can be called with the value and the inputs, like a field's `validate:` rule
- the challenger's escalation, params, adapters, and harness resolve, as a call would resolve them (and its
  `failure_context:` is `true` or `false`)

An experiment whose window has closed is a **warning**, in `report.warnings`. It doesn't make `verify!` fail.

## Testing

Experiments are off under [`Squishling::Testing`](testing.md#experiments): once you install the fake adapter
(`fake_squishling`) or forbid provider calls, every call gets the champion unless a test asks for an arm:

```ruby
llm = fake_squishling do |script|
  script.step(arm: :challenger).reply(priority: "low", team: "api")
  script.step.reply(priority: "high", team: "api")
end

with_challenger(TicketTriage, :haiku_is_enough) { TicketTriage.call(ticket_text: "...", account_id: 1) }
llm.requests_for(arm: :challenger).first.model # => "claude-haiku-4-5"
```

`with_challenger` and `with_champion` put the block's calls on one arm, whatever the window or the share says.

## Five examples

### 1. A cheaper escalation

The method has no implementation, so every call is squished and every call is an exposure. If Haiku and Sonnet both
fail on the challenger, the champion starts over at Sonnet.

```ruby
class InvoiceExtractor
  include Squishling

  squishling escalation: [{ model: "claude-sonnet-5-5", attempts: 2 }, "claude-opus-5-5"]
  purpose "Extract the invoice fields from the vendor's document."
  output_schema do
    string :invoice_number
    number :total
    string :currency, enum: %w[USD EUR GBP]
  end

  squish_experiment :haiku_first do
    hypothesis "Starting with Haiku extracts invoices as well, for less",
      lowers: :cost, holds: [:feedback, :failures]
    window starts_at: "2026-12-01", ends_at: "2026-12-21"
    split_by :vendor_id
    challenger traffic_percent: 25,
      escalation: [{ model: "claude-haiku-4-5", attempts: 2 }, "claude-sonnet-5-5", "claude-opus-5-5"]
  end
end
```

### 2. Prompt tests, one after the other

The first window tests field descriptions against the bare schema. `:corrections` is a signal only the outer-loop
agent knows: it counts clinicians' edits, joined by `record_id`.

```ruby
class PatientParser
  include Squishling

  squishling model: "claude-haiku-4-5", call_id: :record_id
  purpose "Map the record onto the schema."
  output_schema do
    string :patient_name
    string :patient_gender, enum: %w[male female trans unknown]
    array  :symptoms, of: :string
  end

  squish_experiment :hl7_descriptions do
    hypothesis "Field descriptions fix HL7 names and gender codes", lowers: :corrections, holds: :cost
    window starts_at: "2026-12-01", ends_at: "2026-12-14"
    challenger traffic_percent: 50 do
      output_schema_override do
        string :patient_name,   description: "First Last order, even if the source writes it as HL7's LAST^FIRST."
        string :patient_gender, enum: %w[male female trans unknown],
                                description: "\"unknown\" for any code you don't recognize, including HL7's bare O / U / A / N."
      end
    end
  end
end
```

If the descriptions win, they move onto the fields in `output_schema`, and this experiment replaces the first:

```ruby
  squish_experiment :hl7_purpose_too do
    hypothesis "Repeating the rules in the purpose fixes the names the descriptions miss",
      lowers: :corrections, holds: :cost
    window starts_at: "2026-12-15", ends_at: "2026-12-31"
    challenger traffic_percent: 50, append_to_purpose: <<~TEXT
      Name: "First Last" order, even if the source writes it as LAST^FIRST.
      Gender: "unknown" for any code you don't recognize. Never guess.
    TEXT
  end
```

### 3. A harness test

When the judge rejects both samples, the `DisagreementError` reverts to the champion: the caller gets a
single-model answer, and the challenger takes a loss. `holds: :cost` is a strict ask here, since the judged harness
makes at least two requests per call. For the same reason, don't hold `:failures`, which counts every request past
the first: count the reverts in the agent's data instead.

```ruby
class TicketTriager
  include Squishling

  squishling model: "claude-haiku-4-5", call_id: :ticket_id
  purpose "Assign a priority and a team."
  output_schema do
    string :priority, enum: %w[low medium high]
    string :team, enum: %w[billing api mobile infra]
  end

  squish_experiment :judge_pays_off do
    hypothesis "A judge on disagreements halves misrouted tickets", lowers: :reassignments, holds: :cost
    window starts_at: "2026-12-01", ends_at: "2027-01-15", squawk_on_end: true
    challenger traffic_percent: 50, harness: { type: :judged_squishsum, judge: "claude-opus-5-5" }
  end
end
```

### 4. Swapping the implementation

See [The order of the escape routes](#the-order-of-the-escape-routes) for the `UpsTracking` class, which tests a
streaming parser against the old one and reverts on the new parser's own errors.

### 5. Squish more and squish less: two experiments on two methods

```ruby
class CarrierWebhook
  include Squishling

  squishling model: "claude-haiku-4-5"
  purpose "Normalize this carrier's webhook."
  CODED = %w[ups fedex dhl].freeze

  squish :status_update do
    string :status, enum: %w[label_created in_transit out_for_delivery delivered exception]
    string :tracking_number
  end
  squish :customs_declaration do
    string :hs_code
    number :declared_value
  end
  squish_when { |carrier:, **| !CODED.include?(carrier) }

  # The DHL parser is all edge cases. Can the model take DHL?
  squish_experiment :squish_dhl, on: :status_update do
    hypothesis "The model handles DHL as well as the DHL parser", holds: [:feedback, :failures]
    window starts_at: "2026-12-01", ends_at: "2027-01-01"
    split_by :shipper_id
    challenger traffic_percent: 20, squish: ->(carrier:, **) { !%w[ups fedex].include?(carrier) }
  end

  # The model reads every customs form today. Can a parser take them?
  squish_experiment :customs_parser, on: :customs_declaration do
    hypothesis "A parser reads customs forms as well as the model, for less", lowers: :cost, holds: :feedback
    window starts_at: "2026-12-01", ends_at: "2026-12-15"
    challenger traffic_percent: 30, squish: false, implementation: :customs_from_form,
      revert_on: [StandardError]                   # the parser is a week old: anything it raises, serve the champion
  end

  def status_update(carrier:, payload:, **)
    CarrierParsers.fetch(carrier).parse(payload)
  end

  def customs_declaration(carrier:, payload:, **)
    squish!
  end

  private

  def customs_from_form(carrier:, payload:, **)
    CustomsForm.parse(payload)
  end
end
```

- `on:` is required here, because the class has two squished methods.
- In `:squish_dhl`, only DHL calls are exposures. A UPS or FedEx call runs its implementation on both arms, and an
  unknown carrier is squished on both.
- `:squish_dhl` has only `holds:`. Moving DHL onto the model is what the challenger does by construction, so the claim
  is that nothing gets worse. That is how you test retiring code.
- `:customs_parser` needs `squish: false`. Without it, an unknown carrier would still be squished on the challenger.
- `:customs_parser` doesn't hold `:failures`. A young parser with `revert_on: [StandardError]` is expected to
  revert sometimes, and each revert is still reported as a loss for the challenger.
