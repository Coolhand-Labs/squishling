# Apprentice mode: measure the LLM against your hardened path

You have an implementation you trust, and you want to know how well an LLM would do in its place before you let it
answer a single real call. **Apprentice mode** runs both. The caller always gets the hardened result, validated and typed as
usual. Alongside it, Squishling sends the same inputs down the LLM path, compares the two typed results, and hands the
comparison to you. Run it on every call or on a sample, and you get a baseline for the model on real traffic.

```ruby
class TicketTriage
  include Squishling

  squishling model: "claude-haiku-4-5",
    apprentice_mode: {
      when: ->(**) { rand < 0.05 },                       # shadow 5% of calls (default: every call)
      report: ->(match:, metadata:, **) { Stats.increment("triage.apprentice", tags: ["match:#{match}"]) }
    }

  purpose "Triage a support ticket."
  output_schema do
    string :priority
    string :team
  end

  def call(ticket_text:)
    # the mature implementation
  end
end
```

`TicketTriage.call(ticket_text: "...")` returns the hardened result, as it would without `apprentice_mode:`. On the calls
`when:` picks, the LLM runs as well, and `report:` hears how it did.

When the model agrees often enough, put it in front of users with an [experiment](experiments.md): a challenger that
serves a share of real calls, judged on its own feedback. A method uses apprentice mode or an experiment, not both.

## Declaring it

`apprentice_mode:` goes on the class (`squishling apprentice_mode: ...`, inherited by subclasses) or on one method
(`squish :name, apprentice_mode: ...`). It takes:

| Value | Meaning |
|---|---|
| `true` | On, with the defaults: every call, exact comparison, the configured `apprentice_report` |
| a Hash | On, with any of `when:`, `compare:`, `key:`, `report:`, `report_baseline_output:`, `goal:` (below) |
| `false` | Off, for a method or subclass that would otherwise inherit it |

A method's Hash is merged over the class's key by key, so a class can set the `report:` and one method its own `when:`.

| Key | Called with | Default |
|---|---|---|
| `when:` | the method's inputs as keywords, evaluated against the instance (like `squish_when`). Truthy runs the LLM alongside. | every call |
| `compare:` | the hardened result and the LLM's result, then the inputs as keywords, evaluated against the instance (like a harness's `compare:`). Truthy is a match. | with `key:`, the two answers [agree](#classifying-disagreements); otherwise the two results hold exactly the same data |
| `key:` | one result, evaluated against the instance; returns the result's answer (see [Classifying disagreements](#classifying-disagreements)) | none: no `outcome` |
| `report:` | keywords (below); it gets only those it declares, or all with `**`. `false` silences an inherited one. | `config.apprentice_report` |
| `report_baseline_output:` | not called: `false` keeps the hardened result from every outer-loop agent, `true` gives it to them (see [Coolhand Labs](#coolhand-labs)) | `config.apprentice_report_baseline_output` (`true`) |
| `goal:` | not called: a String of at most 2,000 characters saying what decision the shadow test informs (see [Stating the goal](#stating-the-goal)) | none |

```ruby
squish :categorize,
  apprentice_mode: { compare: ->(ruby, llm, **) { ruby.category == llm.category } } # ignore the free-text fields
```

The report hook receives:

| Keyword | |
|---|---|
| `ruby:` | The hardened result (what the caller got; on a background runner, a copy taken before the call returned) |
| `llm:` | The LLM's typed result, or `nil` when the shadow run failed before producing one |
| `match:` | `true` or `false`, or `nil` when there is nothing to compare (the shadow run failed, or `compare:` or `key:` raised) |
| `outcome:` | With [`key:`](#classifying-disagreements), one of `Squishling::Apprentice::OUTCOMES` (`:apprentice_error` whenever `error:` is set, even when the answers were already classified); `nil` without it |
| `error:` | `nil`, or the error that ended the shadow run |
| `inputs:` | The method's inputs, as a Hash |
| `metadata:` | `label:` (`"Class#method"`), `call_id:` and `request_id:` (see [Identifying the request](#identifying-the-request)), `model:` (that answered), `ruby_seconds:` and `llm_seconds:` (how long each path took) |

To report every apprentice in one place, set the hook once:

```ruby
Squishling.configure do |config|
  config.apprentice_report = ->(ruby:, llm:, match:, error:, metadata:, **) do
    ApprenticeLog.create!(label: metadata[:label], match:, error: error&.class&.name,
      ruby: ruby.to_h, llm: llm&.to_h, request_id: metadata[:request_id])
  end
end
```

## Classifying disagreements

"Match or not" hides what kind of disagreement happened. For a classifier or a matcher, "the LLM found an answer where
Ruby found none" is a coverage gain, while "they picked different answers" is an error. Name the answer with `key:`,
and each shadow run gets an `outcome`:

```ruby
squishling apprentice_mode: { key: ->(result) { result.ticket_id } }
```

`key:` is called once with the hardened result and once with the LLM's. Under a nullable schema a result itself can be `nil`, so write
`->(result) { result&.ticket_id }` there. An answer is **empty** when it is `nil`, a String of only whitespace, or an
empty collection (`[]`, `{}`).

| `outcome` | Meaning |
|---|---|
| `:same` | Both have an answer, and it is the same (compared as plain data, like two results) |
| `:both_empty` | Neither has an answer |
| `:baseline_only` | Only the hardened result has one: the LLM missed it |
| `:apprentice_only` | Only the LLM's has one: a coverage gain, or a false positive |
| `:different` | Both have one, and they differ |
| `:apprentice_error` | The shadow run failed: whatever ended it (see [Failures never reach the caller](#failures-never-reach-the-caller)), so whenever the report's `error:` is set |

Without `compare:`, `key:` also decides `match:`: `true` for `:same` and `:both_empty`. With both, `compare:` decides
`match:` and `key:` only the `outcome`. Without `key:` there is no `outcome` (it is `nil`), and `match:` works as above.
`Squishling::Apprentice::OUTCOMES` lists the six.

## What runs, and what doesn't

The shadow run is the method's normal LLM path: its purpose, `squish_context`, escalation or harness, `squish_validate`,
token budget, `squawk` and outer-loop agent all apply. Its requests are marked: `squawk` metadata has `apprentice: true`, an
[outer-loop agent's](outer-loop-agents.md) `call.apprentice` is `true`, and the [Coolhand outer-loop agent](coolhand.md) describes the
workload as `Class#method (apprentice)`. They are also [tagged](#tags) like an experiment's arm.

### Tags

Every request of a shadow run carries an experiment tag of its own, so whatever records it can keep shadow traffic
apart from the method's served calls (and from any [experiment](experiments.md)) without guessing:

| Tag | Value |
|---|---|
| `experiment` | `"Class#method:apprentice"` (an experiment's is `"Class#method/name"`) |
| `arm` | `:apprentice` |
| `fingerprint` | A short hash of what the shadow run sends and how its output is checked: the model or escalation, provider, harness and its options, params, prompt caching, token budget, the declared `purpose` and `append_to_purpose`, the `squish_context` names and sanitizers, the output schema with its fields' `validate:` rules, and `squish_validate`. A Proc counts by where it is defined and any other callable by its class, as in an [experiment's](experiments.md) fingerprint, so editing a rule's body in place, or changing a rule object's arguments, doesn't change it. Otherwise it changes when you change any of them |

They are in `squawk` metadata (with `rescued: false`) and on an outer-loop agent's `call` (`call.experiment`,
`call.arm`, `call.fingerprint`), where an experiment's arm would be. The [Coolhand outer-loop agent](coolhand.md#apprentice-feedback)
sends them with each log. A served call of the same method has none.

It runs only when the implementation answered the call, which means all of these hold:

- It is the outermost call: not a `super`, and not a call nested inside another call of the same method, so a
  recursive method is shadowed once.
- `squish_when` didn't send the call to the LLM, and the method has an implementation.
- The implementation returned normally (an exception propagates as always, with no shadow run).
- It didn't hand the call over with `squish!`, a `squish_rescue`, or a rejected return under `both_paths`.
- Its return value passed the schema.

## Failures never reach the caller

A shadow run can't change what the caller gets. Whatever ends it goes to the report hook's `error:` and to the logger as a
warning, and is never raised. The log line names an exception from your own code by its class only, because its
message may quote the model's output; the full exception is in `error:`. That covers:

- an `InvalidOutputError` or `LLMError` after the escalation,
- a `BudgetExhaustedError`,
- a `ConfigurationError` such as a missing purpose,
- an exception your own `when:`, `compare:`, `key:` or `squish_validate` raised.

`squish_fallback` is not used: the caller already has its result, and the report should show what the model did.

The exceptions are what you'd want to hear about at once:

- An exception your report hook (or an outer-loop agent's `apprentice`) raises propagates on the inline runner, as any of your
  code would. On a background runner there is no caller left to raise to, so it is logged as an error (by class only).
- The errors of [`Squishling::Testing`](testing.md) (an unscripted request in a test) propagate, so a test can't pass
  by accident. On a background runner they are held and raised by the next `Squishling::Apprentice.drain`, which
  `Testing.reset!` calls after each test.

## Running it in the background

By default the shadow run is part of the call: after the hardened result is ready, the LLM runs on the caller's thread,
and then the call returns. To keep the LLM's latency out of the call, give it a runner:

```ruby
Squishling.configure do |config|
  config.apprentice_runner = :thread                         # the built-in pool
  config.apprentice_runner = Squishling::Apprentice::ThreadRunner.new(size: 4, max_queue: 500)  # name: labels its logs
  config.apprentice_runner = ->(job) { MY_POOL.post(&job) }  # your own: call job, eventually
  config.apprentice_runner = :inline                         # the default
end
```

- **`:thread`** is a `ThreadRunner` with 2 threads and at most 100 pending runs. A run beyond that is dropped and
  logged rather than queued without bound. Threads start on first use and again in each forked worker (Puma, Unicorn).
  Pending runs get 5 seconds to finish when the process exits. In Rails, each run is wrapped in the Rails executor,
  as a background job would be.
- **A callable** gets `job`, a Proc that takes no arguments. Call it on whatever thread you like. It can't be
  serialized into ActiveJob or Sidekiq, because it holds the instance it runs against. If the callable raises (a full
  pool refusing the job), that run is dropped and logged; the call still returns its hardened result.
- `Squishling::Apprentice.drain(timeout: 5)` waits for the pending runs: in a test, or a shutdown hook. `Testing.reset!`
  calls it for you, and raises `Testing::SetupError` if runs are still pending after 5 seconds.

Whichever runner you use, the request is built on the caller's thread before the call returns. The purpose procs run
there, and the arguments and `squish_context` values are read there, so later changes to the instance aren't sent.
The rest runs in the job, against the same instance: the escalation (with any `include_when:`), `squish_validate`,
`compare:`, `key:` and the report. Keep those free of state the caller goes on to change, or use the inline runner.

On a background runner the hardened result and the inputs are also copied before the call returns, so a caller that changes
either afterwards isn't seen by `compare:`, `key:`, `squish_validate`, `include_when:`, or the report (`inputs:`). The inputs
are copied all the way down through their Hashes, Arrays, Sets, and Strings; anything else (a model, a Struct, an IO)
can't be copied without running its code, so it is shared, and so is the instance. On the inline runner nothing is
copied, because the call waits for the run.

## Identifying the request

Every squished call that reaches the LLM gets a `call_id` (a UUID, or your own, from
[`Squishling.with_call_id`](outer-loop-agents.md#supplying-your-own-call-id) or a
[`call_id:` declaration](outer-loop-agents.md#declaring-the-call-id), which a shadow run reads unless its `when:` skips the call),
and each of its requests a `request_id`
(`"<call_id>.1"`, `".2"`, ... in the order they start). Outer-loop agents see both on their [`call`](outer-loop-agents.md#the-call), and
`squawk` metadata has the `call_id`. A report's `request_id` names the request whose output was accepted: for an
escalation, the attempt that passed; for a judged squishsum, the sample the judge picked. So the report can be joined
with whatever an outer-loop agent recorded about that request. A call that wasn't shadowed (the LLM answered it) gets its
accepted request from the handle `with_call_id` yields (`accepted_request_id`), since after a retry it is not always `.1`.

### Coolhand Labs

With the [Coolhand outer-loop agent](coolhand.md) active, each apprentice result also goes to Coolhand as **feedback** on that
request:

- a match is sent as "like";
- a mismatch as "dislike", with the hardened result as the revised output.

Over time that gives you the model's agreement rate with your hardened code, per workload, in Coolhand. It needs coolhand
0.12.0 or later, which tags each log with the request's id (`Coolhand.with_context(client_unique_id:)`), and a Coolhand
server that matches feedback by that id (see [Apprentice feedback](coolhand.md#apprentice-feedback)). With an older gem
the logs carry no id, so no feedback is sent and everything else works as before. From coolhand 0.13 the feedback also
waits for its own log when it was queued in the same process. What a person did with the call goes there too (see
[Reporting what a person did](#reporting-what-a-person-did)).

## Reporting what a person did

An agreement rate says how often the model matches your hardened path. It can't say **which answer was right** when they differ, and
that decides whether an apprentice should replace its hardened path. Only what a person does afterwards can answer it: they accept
the hardened path's suggestion, pick something else, or delete the item. `Squishling.record_outcome` reports that, against the
call (or its shadow request), so a comparison of the apprentice and the hardened path can use it.

There are two ways to say which call the outcome is about. Use one of them, never both.

**By call id (simplest).** Give the call an id of your own, with [`with_call_id`](outer-loop-agents.md#supplying-your-own-call-id)
or a [`call_id:` declaration](outer-loop-agents.md#declaring-the-call-id), and name that id when the person acts. There is
nothing to store from the report hook:

```ruby
TicketTriage.call(ticket_text: text, ticket_id: ticket.id) # with `call_id: :ticket_id` declared on the method

# later, in any process: the person was shown the hardened path's suggestion and picked something else (or nothing)
Squishling.record_outcome(
  call_id: ticket.id.to_s,                   # the id you gave the call
  chosen: { priority: "low", team: nil },    # what the person actually chose
  person: current_user.id                    # optional: your own id for them
)
```

The outcome is attached to the call as a whole: Coolhand resolves the call id to the request the apprentice's answer came
from (its accepted request, the one Squishling's own apprentice feedback is on). It needs a Coolhand server that does that
(Coolhand-Labs/coolhand#2652) and, like the rest, an id that is unique to each call: an id reused across calls is ambiguous, and
Coolhand uses the latest call at that time.

**By request id.** Keep two things from the report hook, next to the row you already write: `metadata[:request_id]` (the
shadow request whose output was accepted; after a retry it is `.2` or higher, so never build it from the call id by hand)
and `llm:` (the apprentice's result). Use this when you don't control the call id, or want the outcome on that exact request:

```ruby
Squishling.configure do |config|
  config.apprentice_report = ->(ruby:, llm:, metadata:, **) do
    Suggestion.create!(label: metadata[:label], request_id: metadata[:request_id], apprentice_result: llm&.to_h)
  end
end

# when the person acts
Squishling.record_outcome(
  request_id: suggestion.request_id,         # from the report, stored above
  chosen: { priority: "low", team: nil },    # what the person actually chose
  apprentice: suggestion.apprentice_result,  # optional: the apprentice's result, to compare it with
  person: current_user.id                    # optional: your own id for them
)
```

- `chosen:` is the answer **as the method's `output_schema` describes it**: a result, or a Hash with the same fields. Use
  `nil` fields for "none of them". It is sent as plain JSON, so it compares with both the hardened result and the apprentice's.
- `apprentice:` is sent as the original output. It is optional, and the call is complete without it.
- It is a no-op without an [outer-loop agent](outer-loop-agents.md#outcomes) that takes outcomes (the
  [Coolhand one](coolhand.md#reporting-what-a-person-did) does), so it is safe to leave in place when Coolhand is off.
- It raises `ConfigurationError` for naming neither or both of `request_id:` and `call_id:`, a `request_id` that isn't a String of
  up to 255 characters (a `call_id`, 250) without control or invisible characters, a `nil` `chosen`, an answer that isn't
  plain data or is over 64KB as JSON (below), or a `person:` that isn't a
  String or Integer or isn't usable text (next): a mistake you can see, where an outcome silently dropped would skew the
  comparison.
- The `person:` id is sent as a UTF-8 String (a blank one is left out). Text in another encoding is converted, and a binary
  String is read as UTF-8 bytes, so pass a binary UUID in its text form. Text that isn't valid, is over 250 characters, or
  has control or invisible characters is refused.
- **`chosen:` and `apprentice:` are plain data, and at most 64KB as JSON.** They are read the way a method's arguments are:
  a result, a Hash, an Array, a `Struct` or `Data`, and JSON's own types go through; a class that defines
  [`to_squishling`](inputs.md) is sent as what that returns. A model (an ActiveRecord object, say) is refused, naming its
  class, never sent with every attribute, so pass a Hash of the output's fields (or give the model a `to_squishling`). So is
  a value that holds itself, one nested more than 100 levels, a file (an `Image`, or a `Pathname` or IO, which is never
  opened), `NaN`, or text that isn't valid UTF-8. The error names the
  argument (`chosen:` or `apprentice:`), never its value. Over 64KB serialized (the limit an exposure's `baseline_output` has)
  is refused rather than cut, since a partial answer would mislead: send the fields that decide the comparison.
- **They are your own disclosure, so `report_baseline_output: false` doesn't gate them.** That setting keeps the *hardened result*
  that Squishling itself would read out of the process. `record_outcome` reads nothing: you hand it the answer, and when the
  person kept the hardened path's suggestion that answer is the same data. The call names no class or method, so it couldn't tell
  which one opted out anyway. If a method keeps its result in, pass `record_outcome` only what you mean to share (a Hash of
  the fields that identify the choice, or leave the outcome off); with the Coolhand agent `chosen:` is sent as `revised_output`.

**Report what the person chose, not which side it matched.** Don't report "the user attached this, which is what the model
picked". The person is never shown the apprentice's answer, so they can never confirm the hardened path's: wording like that can only
ever show the apprentice right, and a comparison built on it leans towards the apprentice whatever the truth. Report the
answer the person actually chose, and let the comparison decide which side it agrees with.

A person acts later, often in another process or after a restart, so Squishling keeps no state between calls for this: the
call id is yours, and the request id and the apprentice's result are yours to store if you use them.

With a coolhand gem that has `Coolhand.experiment_service`, each shadow run is also reported as a **shadow test**: a
registration once per [fingerprint](#tags), then a paired exposure per run, with whether it matched, its
[`outcome`](#classifying-disagreements), both paths' latency, its tokens and error class, and the hardened result as
`baseline_output` (see [Shadow tests](coolhand.md#shadow-tests-paired-exposures)). A failed shadow run is reported too.

The hardened result leaves your process this way (and in a mismatch's feedback). To keep it in, set
`report_baseline_output: false`, for every apprentice or for one class or method:

```ruby
Squishling.configure { |config| config.apprentice_report_baseline_output = false } # every apprentice

squishling apprentice_mode: { key: ->(result) { result.ticket_id }, report_baseline_output: false } # this class
squish :summarize, apprentice_mode: { report_baseline_output: true } # this method shares it again
```

The method's setting wins over the class's, and the class's over the config's, so a method can share its result when
the rest are kept in, or the reverse. A subclass that declares its own `apprentice_mode:` replaces its parent's whole
Hash rather than merging with it, so it must repeat `report_baseline_output: false` to keep the parent's opt-out. Where it is `false`, no outer-loop agent is given the result: the exposure has no
`baseline_output`, and a mismatch's feedback no `revised_output`.

## Stating the goal

`goal:` says, in prose, what the shadow test is for: the decision it informs, and what a wrong call would cost. It is
not a setting of the shadow run, and changes nothing about how it runs or is compared. It goes on the class or the
method like the other keys (a method's wins), and is checked when the class loads: valid text that isn't blank, of at
most 2,000 characters. Leaving it out (or `nil`) inherits the class's; there is no value that clears an inherited goal
for one method. A subclass that declares its own `apprentice_mode:` replaces its parent's whole Hash, goal included,
so a subclass that only rewords the goal must repeat every other key it wants to keep (its `when:`, and
`report_baseline_output: false` if the parent opts out). Like any Hash, one holding only `goal:`
turns apprentice mode on (for every call, without a `when:`), even on a method whose class has it off.

```ruby
squishling apprentice_mode: {
  when: ->(**) { rand < 0.05 },
  goal: "Replace Ruby receipt matching; a wrong match costs a refund, so only switch if the model is at least as " \
        "accurate on receipts over $500."
}
```

An outer-loop agent gets it as the review's `goal` (see [Apprentice reviews](outer-loop-agents.md#apprentice-reviews)),
and the [Coolhand agent](coolhand.md#shadow-tests-paired-exposures) sends it as `goal` in the shadow test's
registration, where Coolhand's experiment advisor judges the results against it. It is never sent to the model's
provider. **It is sent to Coolhand, and from there to Coolhand's advisor LLM, so keep secrets, credentials, and
personal data out of it.**

The goal isn't part of the [fingerprint](#tags), so rewording it doesn't start a new shadow test: each process sends
the goal it was deployed with when it registers. During a rolling deploy, old and new processes can send both versions
until the old ones stop.

## Turning it off

`config.apprentice_enabled = false` stops every shadow run, whatever the classes declare: a kill switch for an incident,
or for an environment where the LLM shouldn't run. Calls keep returning their hardened results.

## Testing

A shadow run makes real requests, so a class's existing tests start failing once it declares `apprentice_mode:` (a
forbidden or unscripted request). [`Squishling::Testing`](testing.md#apprentice-mode) turns shadow runs off for the
tests that don't care (`disable_apprentice!`), scripts them separately (`script.apprentice`), and records their reports
(`with_apprentice`):

```ruby
fake_squishling { |script| script.apprentice.reply(priority: "low", team: "api") }
capture = with_apprentice { TicketTriage.call(ticket_text: "Checkout is down") }
capture.reports.first.match # => false
```

[`Squishling.verify`](verifying.md) flags an `apprentice_mode:` declared on a method with no implementation (a
class's `apprentice_mode:` simply skips its LLM-only methods), and a `when:`, `compare:` or `key:` that can't take what
it is called with. A method whose body only raises `NotImplementedError` counts as implemented to `verify`, which can't
tell the stub from real Ruby: give it `apprentice_mode: false`, since it never answers a call itself and so is never
shadowed.
