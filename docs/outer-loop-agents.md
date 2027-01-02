# Outer-loop agents

An outer-loop agent wraps every provider request Squishling makes, so another tool can see it while it happens: open a
tracing span, tag the request, set a thread-local. It is the around-style counterpart to [`squawk`](failures.md#observing-every-attempt-squawk),
which reports each attempt only after it is over.

Squishling ships one, for [Coolhand Labs](coolhand.md), and uses it automatically when the `coolhand` gem is configured.
Any object that responds to `around(call)` is an outer-loop agent:

```ruby
class TracingAgent
  def around(call)
    Tracer.in_span("squishling #{call.label}", attributes: { "model" => call.model, "role" => call.role.to_s }) do
      yield
    end
  end
end

Squishling.configure { |config| config.outer_loop_agent = TracingAgent.new }
```

`around` must yield exactly once. The block makes the request, so the outer-loop agent runs around it, on the thread that
makes it: for the concurrent samples of the squishsum harnesses, that is a worker thread, so thread-locals set by the
outer-loop agent are visible to the HTTP call. What `around` returns is ignored. One that never yields, or yields twice,
raises `ConfigurationError`.

An outer-loop agent *observes* the loop; it does not steer it. It sees the request's metadata, its token usage, and (if it
asks for them) the failure messages of rejected responses. Through `around` it never sees the method's inputs, its context,
or the model's output; it sees the model's output (and the sanitized `input`, as `squawk` does) only if it defines a
[`report`](#reports-and-output-report) method on purpose. What it returns is
ignored, and it can't change the request, the retries, or the result.

> **Renamed from "observer".** Before this rename it was `config.observer`, `Squishling::Observer`,
> `Squishling::Observers::Coolhand`, and `Squishling::Testing::Observer`. The old names are gone, with no aliases:
> use `config.outer_loop_agent`, `Squishling::OuterLoopAgent` (with `Call`, `Usage`, and `Rejection`),
> `Squishling::OuterLoopAgents::Coolhand`, and `Squishling::Testing::OuterLoopAgent`. The hooks your object defines
> (`around`, `apprentice`, `invalid_output`) keep their names, so an existing object works as it is.

## What `yield` returns

The block returns a `Squishling::OuterLoopAgent::Usage`: the request's `input_tokens` and `output_tokens`, the
`cache_read_tokens` and `cache_write_tokens` of [prompt caching](configuration.md#prompt-caching) (each nil when the
provider didn't report them) and the `model` that answered. That is enough to meter spend:

```ruby
class SpendAgent
  def around(call)
    usage = yield
    Metrics.increment("squishling.tokens.in", usage.input_tokens.to_i, tags: ["label:#{call.label}"])
    Metrics.increment("squishling.tokens.out", usage.output_tokens.to_i, tags: ["label:#{call.label}"])
  end
end
```

Neither `Usage` nor the `call` includes the model's output; Squishling returns the real response to its own caller, whatever `around`
returns. If the request fails, the error is raised through `yield`, so a `begin/ensure` in `around` still runs.

## `config.outer_loop_agent`

| Value | Meaning |
|---|---|
| `nil` (default) | The Coolhand outer-loop agent when `coolhand` is loaded and configured, otherwise none |
| `:coolhand` | The Coolhand outer-loop agent, always. Raises `ConfigurationError` if the gem is missing or too old |
| `{ type: :coolhand, raise_errors: true }` | The same, and it [raises instead of logging](coolhand.md#raise_errors-for-development) what Coolhand can't do: for development |
| any object responding to `around` | That outer-loop agent |
| `false` | None, even when Coolhand is configured |

Anything else raises `ConfigurationError` when you assign it.

## The `call`

`around` receives a `Squishling::OuterLoopAgent::Call` (a `Data`) describing the request:

| Field | |
|---|---|
| `label` | `"Class#method"` |
| `purpose` | The purpose text sent as the system prompt (after `purpose` procs and `append_to_purpose` sections are resolved). It is the whole prompt, including any source you pass to `append_to_purpose` and whatever your `purpose` procs return, so treat it as sensitive: don't log it to a place the prompt itself shouldn't go |
| `handed_off` | `true` when a `squish!` call, a `squish_rescue`, or a hardened return rejected under [`both_paths`](failures.md#when-the-hardened-path-fails) sent the call to the LLM, `false` when `squish_when` or a missing implementation did |
| `harness` | The harness type (`:escalation`, `:squishsum`, `:judged_squishsum`, or a [custom one](harnesses.md#custom-harnesses)) |
| `role` | `nil` for an escalation attempt, `:sample` or `:judge`, as in `squawk`'s `metadata` |
| `sample` | `"a"`, `"b"`, ... for a sample, else `nil` |
| `attempt`, `attempts` | This request's 1-based position in the steps it was asked on, and how many there are: the escalation's expanded steps (or, for a custom harness, those passed to `run.escalate`), the sample's stage, or the judge's steps |
| `model`, `provider` | The step's model and provider (`provider` is `nil` unless declared) |
| `adapter` | The name of the [adapter](adapters.md#mixing-adapters-in-one-escalation) the step picked (`nil` for the default one) |
| `request` | `:chat`, or `:judgment` for a System One judge |
| `call_id` | The squished call this request belongs to (a UUID, or your own id from [`with_call_id`](#supplying-your-own-call-id) or a [`call_id:` declaration](#declaring-the-call-id), shared by all its requests) |
| `request_id` | This request: `"<call_id>.<n>"`, numbered in the order the call's requests start |
| `apprentice` | `true` for the requests of an [apprentice's](apprentice.md) shadow run, else `false` |
| `experiment`, `arm`, `fingerprint` | For a call an [experiment](experiments.md) assigned: the experiment (`"Class#method/name"`), the arm that made this request (`:champion` or `:challenger`), and the challenger's fingerprint. For an [apprentice's](apprentice.md#tags) shadow run: `"Class#method:apprentice"`, `:apprentice`, and the apprentice's fingerprint. `nil` otherwise |

It carries metadata, plus the rendered `purpose`. The method's inputs, its context, and the model's output never reach
`around`: it gets the request's token [`Usage`](#what-yield-returns) back, and output comes only through
[`report`](#reports-and-output-report) (or [`squawk`](failures.md#observing-every-attempt-squawk)). (The other exceptions
are an apprentice's hardened result, which `apprentice(review)` gets, and the failure messages `invalid_output(rejection)`
gets, which can quote a key name the model chose or a value your own validators put in their messages; see below.)

## Supplying your own call id

To join Squishling's logs and feedback to your own records, give the call an id of your own:

```ruby
Squishling.with_call_id("ticket-123") { triage.call(ticket) }
```

The first squished call started inside the block uses `"ticket-123"` as its `call_id`, and its requests are
`"ticket-123.1"`, `"ticket-123.2"`, ... Any other squished call in the block (a second one, or one the first makes)
gets its [declared](#declaring-the-call-id) `call_id:` if it has one (then keeping that unique is up to the
declaration), else a generated UUID, so no two requests in the block share an id. The first call keeps the id even when it runs its
hardened path and never reaches the LLM. Across blocks, uniqueness is yours to keep: reusing an id (a job retried
under the same ticket id, say) repeats `request_id`s such as `ticket-123.1`, and Coolhand feedback matched by
`client_unique_id` then becomes ambiguous. The id is a String of 1-250 characters without surrounding
whitespace and without control or invisible (zero-width, bidi, line-separator) characters, or `with_call_id` raises
`ConfigurationError`. A call that fails to bind its arguments doesn't use the id. It is fiber-local, so it applies to calls
made on the block's own fiber, not to those on threads or fibers the block starts (give those their own
`with_call_id`); an [apprentice](apprentice.md) shadow run uses it wherever the run happens.

`with_call_id` yields a handle to the block: `call.call_id` is the id, and `call.accepted_request_id` is the id of the
request whose output the call accepted, once the call has ended. Requests are numbered in the order they start, so after
a retry or an escalation that is `"ticket-123.2"` or higher, not always `.1`; store it if you send feedback later. It is
`nil` when the call only ran Ruby, ended on a `squish_fallback` or an error, or hasn't finished. It covers the call that
took the id (under a sample harness, the request of the sample whose output it returned, the judge's pick for a judged
one), not an apprentice's shadow run (its report's and review's `request_id` name the request that shadow
accepted). A block (or proc) that takes no argument works as before.

### Declaring the call id

If every call has an id of its own, say where it is, instead of wrapping each call site:

```ruby
class RecordTriage
  include Squishling

  squishling model: "claude-haiku-4-5", call_id: :record_id # an input of the method

  def call(record_id:, text:)
    # the implementation
  end
end

RecordTriage.call(record_id: "rec-42", text: "...") # call_id "rec-42", requests "rec-42.1", ...
```

`call_id:` takes the name of an input (a Symbol), or a Proc that gets the inputs as keywords and returns the id, such
as `->(ticket:, **) { "ticket-#{ticket.id}" }` (the `**` is for the method's other inputs). Set it on the class or, with `squish :call, call_id: ...`, on one method
(the method's wins; `false` turns off an inherited one; subclasses inherit it). The value is used as text (an Integer or
Symbol is converted), must be a valid id as above, and a `nil` one gives that call a generated UUID. The input
must be a String, Symbol or Integer (anything else raises). It is read when the call reaches the LLM, or when an
apprentice shadows it (its `when:` skipping the call skips this too), so a call that only takes the hardened path never evaluates it. Nested
calls each get their own. An id from `with_call_id` wins for the call it names, and the declaration isn't read for that
call. Declared on a class, it applies to every squished method of the class: a method without the input gets a
generated UUID (a Proc that requires it raises `ArgumentError`), and `Squishling.verify` flags it, so give such a method
its own `call_id:` or `false`. Verify also checks that the Proc takes the inputs.

An id that names an entity (a record id) repeats whenever that entity is processed again, and then so do the request ids.
Squishling logs a warning once per method the first time it sees a declared id twice among that method's last 1,000
ids (naming the method, never the id), since feedback matched by `client_unique_id` can't tell such calls apart. Declare an id unique to each call if you
send feedback by it.

The id reaches outer-loop agents, `squawk` metadata, apprentice reports and, through the Coolhand outer-loop agent, Coolhand
(see [Correlating with your own ids](coolhand.md#correlating-with-your-own-ids)). It never goes to the provider. Because it
leaves your process to those tools, don't put personal data in it.

## Apprentice reviews

An outer-loop agent that also responds to `apprentice(review)` is told how each [apprentice](apprentice.md) shadow run went, after
its report hook. The `Squishling::Apprentice::Review` (a `Data`) has:

- `label`: `"Class#method"`.
- `call_id`: the shadow run's call, `nil` when it ended before it started (`when:` or building the request raised).
- `request_id`: the request whose output was accepted, `nil` when none was.
- `model`.
- `ruby`: the hardened result, as plain JSON data, or `nil` when `report_baseline_output` is `false` for the apprentice
  (declared on the method or class, or `config.apprentice_report_baseline_output`).
- `match`: `true`, `false`, or `nil` when there was nothing to compare.
- `error`: the class of the error that ended the run, or `nil`. Only the class is passed, because an
  `InvalidOutputError` carries the model's output.
- `outcome`: the run's [classification by `key:`](apprentice.md#classifying-disagreements), or `nil` without one.
- `experiment`, `fingerprint`: the apprentice's [tags](apprentice.md#tags) (`nil` when they couldn't be built), and
  `settings`: what it sends its requests with, as plain data (the model or escalation, and the provider, harness and
  params when set).
- `request_ids`: every request the run made (`[]` when it made none).
- `latency_ms` (the shadow run; `nil` when it never started) and `baseline_latency_ms` (the implementation).
- `tokens`: the run's tokens by kind (`input`, `output`, `cache_read`, `cache_write`), `nil` when it made no request.
- `occurred_at`: when the run ended, before the report hook ran (UTC).
- `report_baseline_output`: `false` when the apprentice withholds the hardened result.
- `goal`: the apprentice's [`goal:`](apprentice.md#stating-the-goal), or `nil`.

It never carries the model's output. Because it does carry the hardened result (unless withheld), a reviewing outer-loop
agent sees the method's output, which a request's `around` never does. A `Review` built with only the first seven
members still builds: the rest default.

The [Coolhand outer-loop agent](coolhand.md#apprentice-feedback) uses `apprentice` to send the hardened result as feedback on the
request, and the run as a [shadow test's exposure](coolhand.md#shadow-tests-paired-exposures).

## Outcomes

An outer-loop agent that also responds to `outcome(outcome)` is told when the app calls
[`Squishling.record_outcome`](apprentice.md#reporting-what-a-person-did) to report what a person did with an
[apprentice](apprentice.md) call. The `Squishling::OuterLoopAgent::Outcome` (a `Data`) has:

- `request_id`: the shadow request the choice is reported against, as the apprentice's report named it, or `nil` when the app
  named the call instead.
- `call_id`: the id the app gave the call, or `nil` when it named a request. Exactly one of the two is set.
- `chosen`: the answer the person chose, as plain JSON data (at most 64KB serialized; a non-plain object is refused).
- `apprentice`: the apprentice's result as plain JSON data (the same limits), or `nil` when the app didn't pass it.
- `person`: the app's own id for the person, as a UTF-8 String, or `nil`.

These are values the app passed in on purpose: Squishling reads no model output for them. The call raises nothing for an agent
without the method, and the agent's own exceptions propagate. The [Coolhand outer-loop agent](coolhand.md#reporting-what-a-person-did)
uses `outcome` to send the choice as feedback from a person.

## Experiments

An outer-loop agent that also responds to `experiment(exposure)` is told about each exposed call of an
[experiment](experiments.md): a call the champion and the challenger would answer differently, on either arm, once the
call is done. Squishling counts nothing and decides nothing, so this is how an agent measures an experiment. The
`Squishling::OuterLoopAgent::Exposure` (a `Data`) has:

- `experiment`, `name`, `label`: `"Class#method/name"`, the experiment's own name, and `"Class#method"`.
- `arm`: `:champion` or `:challenger`. A call the champion answered after the challenger failed stays the
  challenger's.
- `fingerprint`: a short hash of what the challenger changes and how calls are split. It changes when someone edits
  the challenger, not when `traffic_percent` is ramped.
- `hypothesis`: an `Experiment::Hypothesis` (`text`, `lowers`, `raises`, `holds`, each a list of signal Symbols).
- `goal`: the experiment's [`goal:`](experiments.md#the-goal), or `nil`. An `Exposure` built without it still builds.
- `starts_at`, `ends_at`: the window (`starts_at` is `nil` when it has no start).
- `traffic_percent`: the challenger's share when the call was assigned.
- `unit`: how calls are grouped: `{ kind: "call" }`, `{ kind: "input", name: "account_id" }`, or
  `{ kind: "rule", name: "file:line" }`. Never a unit's value.
- `unit_bucket`: which of the 10,000 assignment buckets the call's unit fell in. Calls of one unit share it, so an
  agent can group them.
  It is a pseudonym, not a secret: the hash is unsalted, so where units are few and guessable (small integer ids) a
  receiver can match candidates to it. Treat it like the id (see [Trust](experiments.md#trust)).
- `challenger`: what it changes, `{ changed: [...], settings: {...} }` (prompt text in full, a Proc by where it is
  defined).
- `squawk_on_end`: whether the experiment sends a squawk report when its window closes.
- `call_id`, `request_ids`, `accepted_request_id`: the call, every request it made (both arms'), and the one whose
  output was accepted (`nil` when an implementation answered).
- `loss_request_id`: the challenger's last request before it reverted, else `nil`.
- `facts`: an `OuterLoopAgent::ExposureFacts`: `squished`, `tokens` (`{ input:, output:, cache_read:, cache_write: }`),
  `latency_ms`, `attempts` (requests made), `fallback` (`squish_fallback` answered), `reverted` (the champion answered
  because the challenger failed), `error` (a class name), and `error_message` (only when `reverted`: a Squishling error's message, or the class name of one of your own;
  see [A revert is a loss](experiments.md#a-revert-is-a-loss-for-the-challenger)).
- `occurred_at`: when the call finished, in UTC.

It never carries the call's inputs or output. Every exposure is reported, the calls nothing went wrong with included,
so an agent always has the total to divide by.

An agent that responds to `experiment_ended(ending)` is told once per process, the first time a call finds the
window closed. The `Squishling::OuterLoopAgent::ExperimentEnd` has `experiment`, `name`, `label`, `fingerprint`,
`ends_at`, and `noticed_at`. A fleet tells it once per process, so dedupe on the experiment and fingerprint. It runs
inline on the first call that finds the window closed, so an exception it raises (or one the `squawk_on_end:` report's
sinks raise) is logged by class, never raised, and isn't retried: unlike the agent's other hooks, it can't end a call.

### Stopping an experiment early

An agent that responds to `experiment_running?(key, fingerprint)` can end an experiment before its window closes: when
it returns `false`, every call of that experiment gets the champion, untagged and unreported, and a warning is logged
once per revision. Any other answer (`true`, `nil`), or no such method, leaves the experiment running, so Squishling
itself still decides nothing about the hypothesis. It is asked on the call's thread before each call is assigned, so
answer from memory and refresh from your backend in the background: a call must never wait on a network. The
fingerprint is passed too, so an agent can stop one revision and let a changed challenger run. A revision the agent
stops sends no exposures, so a backend that learns of revisions from exposures doesn't hear of a new one while the
agent answers `false` for it.

The [Coolhand outer-loop agent](coolhand.md#experiments) defines all three. Exceptions they raise propagate, like any
outer-loop agent's, with two exceptions: an exception `experiment` raises while the call is already failing is logged (by
class) so the call's own error is the one raised, and `experiment_ended` is always logged by class and never raised (see
above). `experiment_running?` propagates: it is asked on every call, so a broken one is loud, not silent.

## Invalid output

An outer-loop agent that also responds to `invalid_output(rejection)` is told about every response that failed the output check
(not a failed request: with no response, there is nothing to attach to), as it is rejected and before the call retries,
escalates or raises. The `Squishling::OuterLoopAgent::Rejection` (a `Data`) has:

- `label`, `call_id`, `request_id`: the method, the call, and the request whose response was rejected.
- `role`, `sample`, `attempt`, `attempts`, `model`, `apprentice`: where the request sat, as in [the call](#the-call).
- `errors`: the `InvalidOutputError::Detail` list (`message`, `source`) that goes back to the model: parse, schema,
  field `validate:` and `squish_validate` messages. A detail with `model_derived?` can quote a key name the model chose
  (kept to one line and cut to 100 characters), and your own `validate:` and `squish_validate` messages can
  interpolate the values they checked.

Every outer-loop agent that defines the hook gets these messages, whatever it does with them, and so do the re-ask the model
receives and `InvalidOutputError#message`; the sanitizer doesn't see them (they are built from the raw input). Keep
your own messages to the field and the constraint, never the value.

It carries messages, never the response. The [Coolhand outer-loop agent](coolhand.md#validation-feedback) uses it to send each
message as feedback on the request. An exception it raises propagates, like any outer-loop agent's.

## Reports and output (`report`)

An outer-loop agent that defines `report(output:, metadata:, error:)` is sent the same reports [`squawk`](failures.md#observing-every-attempt-squawk)
makes, so one object can both wrap the request and record what came back, instead of also configuring a `squawk` hook:

```ruby
class TracingAgent
  def around(call, &) = Tracer.in_span("squishling #{call.label}", &)

  def report(output:, metadata:, error:)
    Tracer.current_span.add_event("attempt", attributes: { "attempt" => metadata[:attempt], "ok" => error.nil? })
    ErrorTracker.capture(error, extra: { output: }) if error
  end
end
```

The keywords, and every `metadata` key (`attempt`, `final`, `repeated`, `code_fence`, `role`, `sample`, `stopped`, `call_id`,
`apprentice`, ...), are those of `squawk`: see its [table](failures.md#observing-every-attempt-squawk). `report` takes
only the keywords it declares, or all of them with `**`; it is checked when you assign the agent, so a `report` that takes
positional arguments, or requires an unknown keyword, raises `ConfigurationError` at setup.

This is the one place output reaches an outer-loop agent, and it only does if the agent defines `report`. An agent
with only `around` (or `apprentice`, or `invalid_output`) is never sent output, so output can't reach an agent by
accident. Like `apprentice` and `invalid_output`, it is called only when the agent defines it, an exception it raises
propagates unchanged, and it runs on the thread that makes the report: the caller's, for samples too, since only a
sample's request runs on a worker. The Coolhand outer-loop agent doesn't define `report`.

**It follows squawk's scoping.** `report` is another destination for squawk's reports, not a second mechanism with its
own rules:

- `squawk_on:` (config, class, method) narrows what `report` receives exactly as it does the `squawk` hook, and a
  [stopped call](failures.md#a-call-that-is-stopped) is reported to it once, with no output.
- `squawk: false` (on a method, a class, or `config.squawk`) silences `report` too. That is the per-class and
  per-method off switch for output leaving the process, so a class that handles sensitive data can still opt out, and
  an agent can't route around it.
- Nothing else is needed: `report` is called whether or not a `squawk` hook is also set. With both, the `squawk` hook
  runs first, and an exception it raises propagates before `report` is called for that attempt.

A method named `report` on an outer-loop agent is taken as this hook, so an agent that already had an unrelated
`report` needs it renamed (one with positional arguments raises `ConfigurationError` when assigned).

`squawk` itself is unchanged and stays the way to send output somewhere for one class or method, with a hook of its
own. Use `squawk` for a per-class sink (this class's rejections to an error tracker), and `report` when the tool that
wraps your requests should also get what came back.

## Optional hooks, and whose job they are

`around` is the only method an outer-loop agent must define. Squishling calls each of the others (`apprentice`,
`outcome`, `invalid_output`, `report`, `experiment`, `experiment_ended`, `experiment_running?`) only when the agent responds to it, and otherwise does
nothing: an agent that doesn't care about experiments simply doesn't define `experiment`. What an agent does with what
it is told, and what its backend can take, is the agent's job, not Squishling's. Squishling holds no rule of any one
backend. The [Coolhand outer-loop agent](coolhand.md#never-breaking-a-call), for example, skips an experiment whose key
Coolhand can't take, and feature-detects every coolhand gem version, logging what it can't send instead of raising it.

## Errors

An outer-loop agent is your code: an exception it raises (from `around`, `report`, or any optional method) propagates
unchanged, and is never retried, escalated, or handed to
`squish_fallback`. Squishling maps a failed request onto `LLMError` or `ConfigurationError` inside the block, so `around` sees those and
can rescue them or let them pass. If `around` rescues one and returns normally, Squishling raises it again: an
outer-loop agent can watch a failure, not swallow it.

The one exception is `experiment_ended`: it runs on the first call that finds an experiment's window closed, so an
exception it raises is logged by class and never raised, and the notice isn't retried (see
[Experiments](#experiments)).
