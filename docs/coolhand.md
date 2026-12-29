# Coolhand Labs

Squishling ships an [outer-loop agent](outer-loop-agents.md) for [Coolhand Labs](https://coolhandlabs.com/). With it, every LLM call a
squished method makes is filed under a named **workload** and **template** in Coolhand. Squishling knows exactly
where each call sits (which method, which escalation level, which sample, which judge), so it declares that for you.

## Setup

Add and configure the [`coolhand`](https://github.com/Coolhand-Labs/coolhand-ruby) gem as described in
[Measuring token spend](measuring-tokens.md#coolhand-labs). **That's all.** Squishling defaults to the Coolhand
outer-loop agent whenever Coolhand is already available in your codebase: loaded, with an `api_key`, and not disabled
(`config.enabled = false`). Nothing is added to Squishling's dependencies, and nothing happens when the gem isn't
there. It needs a version of the `coolhand` gem that has `Coolhand.with_context` (declared workloads); with an older
one, the outer-loop agent stays off.

To turn it off, set `outer_loop_agent` to `false`:

```ruby
Squishling.configure do |config|
  config.outer_loop_agent = false # never declare, even though Coolhand is configured
end
```

The other settings:

```ruby
Squishling.configure do |config|
  config.outer_loop_agent = :coolhand # always declare; raises ConfigurationError now if the gem is missing or too old
  config.outer_loop_agent = nil       # the default: declare when Coolhand is loaded and configured
  config.outer_loop_agent = { type: :coolhand, raise_errors: true } if Rails.env.development? # fail loudly
end
```

To report somewhere else, or as well, use any [other outer-loop agent](outer-loop-agents.md). `config.outer_loop_agent` holds one.

## What is declared

Each request runs inside `Coolhand.with_context(reporter: "squishling", workload: ..., template: ...)`, so Coolhand's
Net::HTTP interception tags it with the declaration.

| | Key | Name |
|---|---|---|
| Workload | `Class#method` | `Class#method` (its `description` is `Class#method`, or `Class#method (rescue)` when a [`squish!`](routing.md#handing-off-to-the-llm-with-squish) call handed it to the LLM) |
| Template | `Class#method/<role>` | `Class#method · <role>` |

`<role>` is where the request sits:

| Role | Request |
|---|---|
| `squish:L<n>` | Attempt *n* (1-based) of the [escalation](configuration.md#models-and-escalation), counting each attempt of each step (a [custom harness](harnesses.md#custom-harnesses) that escalates stage by stage restarts at L1 for each) |
| `sample:a`, `sample:b`, ... | A [squishsum](harnesses.md) sample (which runs on a worker thread; the declaration is made on that thread) |
| `judge` | A harness's judge, chat or System One (all of a judge's attempts share this one template) |

So `Parser#call/squish:L2` is the second attempt of `Parser#call`, e.g. `Parser#call · squish L2` in Coolhand.

- The model is deliberately not in the key. It is on the log, and the position is the stable identity.
- Repeated attempts on the same step count as separate levels, because the level is the attempt's position in the
  expanded escalation.
- A request whose key Coolhand would reject is left undeclared rather than breaking the call: one over 255 characters,
  or with control or invisible characters, whitespace at either end, a leading, trailing or doubled `/`, or text
  outside ASCII that isn't valid UTF-8.
- Squishling's declaration is made inside any `Coolhand.with_context` you wrapped around the call, so for the fields it
  sets, Squishling's wins.
- The description never contains the purpose text, which can be a proc that differs per call. The workload's key
  and name stay `Class#method` either way, so calls that went through `squish!` and calls that didn't share one
  workload.
- With coolhand 0.12.0 or later (whose `Coolhand.with_context` takes `client_unique_id:`), each request is also tagged
  with its [`request_id`](outer-loop-agents.md#the-call), so feedback can name it (see below). A request that is left
  undeclared is tagged too.
- `outer_loop_agent = :coolhand` loads the gem when it is assigned, so assign it after `coolhand` is available (the default
  needs no ordering).

## Correlating with your own ids

Give a call your own id (with `with_call_id`, or a [`call_id:` declaration](outer-loop-agents.md#declaring-the-call-id)), and Coolhand's `client_unique_id` for its requests is built from it (`"<id>.1"`, `"<id>.2"`, ...),
so you can send feedback against a request without storing Squishling's UUID:

```ruby
request_id = nil
Squishling.with_call_id("ticket-123") do |call|
  triage.call(ticket)
  request_id = call.accepted_request_id # "ticket-123.1", or ".2" and up after a retry or escalation
end

# With coolhand 0.13 or later this waits (up to 5 seconds) for that request's own log, so no Coolhand.flush is needed.
# On 0.12, call Coolhand.flush first: logs are sent in the background and the feedback could arrive before its log.
Coolhand.feedback_service.create_feedback(client_unique_id: request_id, sentiment: "like")
```

Requests are numbered in the order they start, so the request whose output was accepted is `"<id>.1"` only when nothing
was retried or escalated. Feedback belongs on the accepted one: read it from the handle `with_call_id` yields
(`accepted_request_id`, `nil` when the call ran only the hardened path or a fallback answered), or from a report's or review's
`request_id` for an [apprentice](apprentice.md#identifying-the-request) shadow run.

It needs coolhand 0.12.0 or later, and the id and reuse rules in [Outer-loop agents](outer-loop-agents.md#supplying-your-own-call-id).

## Validation feedback

Every response that fails the output check (not valid JSON, off the schema, or rejected by a field
[`validate:` rule](schemas.md) or `squish_validate`) also becomes feedback in Coolhand, on the request that produced it:
one `sentiment: "dislike"` per failure message, with the message as the explanation:

```
TicketTriage#call output rejected (validator): priority: must not be low
```

The `(source)` is `parse`, `schema` or `validator`, and an explanation is cut at 1,000 characters. A reply to a
squishsum sample or a judge says so (`TicketTriage#call sample a output rejected ...`). A response that fails
three checks gets three feedbacks; every retry or escalation attempt that is rejected gets its own. A failed request
(an `LLMError`) has no response, so it gets none.

It needs what [apprentice feedback](#apprentice-feedback) needs (coolhand 0.12.0 or later, and a server that matches
feedback by `client_unique_id`), and it is sent from one background worker, in order: each one is an HTTP request,
which the call shouldn't wait on (newer coolhand gems also hold feedback until its request's log has been delivered, up
to a timeout). At most 100 rejections wait to be sent; a burst of them, or a slow Coolhand, drops the rest with a
logged warning, so a model that keeps failing can't pile up threads. A failure to send is logged as a warning, never
raised.

When the process exits, feedback still waiting gets a few seconds to be sent, so a short-lived script that exits
right after a call can still lose some. The messages are what went back to the model, so they can quote a key
name the model chose (kept to one line and cut to 100 characters), or whatever your own `validate:` and
`squish_validate` messages interpolate. Coolhand already holds the full response in its log of the request, but if you
don't want the messages there, turn it off:

```ruby
Squishling.configure do |config|
  config.coolhand_rejection_feedback = false # default true
end
```

Other outer-loop agents that respond to [`invalid_output`](outer-loop-agents.md#invalid-output) are told of rejections whatever this says.

## Apprentice feedback

With [apprentice mode](apprentice.md), every shadow run also becomes feedback in Coolhand on the request whose output was
accepted:

| Shadow run | Feedback |
|---|---|
| The LLM matched the hardened result | `sentiment: "like"` |
| It differed | `sentiment: "dislike"`, with the hardened result (JSON) as `revised_output` (left out under [`report_baseline_output: false`](#shadow-tests-paired-exposures), and when over 64KB, in which case the explanation says "too large to include") |
| The shadow run failed, or `compare:` or `key:` raised | none |

"Matched" is the report's `match:`: with [`key:`](apprentice.md#classifying-disagreements) and no `compare:`, it follows
the answers, so `:same` and `:both_empty` are liked.

The feedback finds its log by `client_unique_id`, the request's `request_id`. So it needs:

- **coolhand 0.12.0 or later**, which tags each log with that id (`Coolhand.with_context(client_unique_id:)`).
  Squishling checks for it: with an older gem, no feedback is sent and everything else works as before.
- **A Coolhand server that stores `client_unique_id` on logs and matches feedback by it**, which Coolhand added
  alongside coolhand 0.12.0.

Squishling doesn't depend on the coolhand gem; add `gem "coolhand", ">= 0.13"` to your own Gemfile (0.12 works, see
below). The feedback is sent from the shadow run's job as soon as the run ends. Coolhand sends its logs from a
background queue. With coolhand 0.13 or later, feedback that names a `client_unique_id` waits (up to 5 seconds) for
that request's own log, and only that log, and is not posted if the log failed to send; this covers logs queued in the
same process, so a custom `apprentice_runner` that hands the job to another process can still send feedback ahead of
its log. With 0.12 the feedback can reach Coolhand before the log it names; whether it is still attached then is up to
the Coolhand server, which matches the two by `client_unique_id`. Coolhand's `create_feedback` returns `nil` on a
failure and never retries it, and Squishling doesn't either. With a [background runner](apprentice.md#running-it-in-the-background),
sending it adds nothing to the call's latency. Each apprentice request's workload is described as
`Class#method (apprentice)`, under the same workload and template keys as the method's other calls.

A server keeps a workload's description only from the request that created it, so the description alone can't tell
shadow traffic from served traffic. With a coolhand gem whose `with_context` takes `experiment_key:`, `arm:`, and
`fingerprint:` (see [Tags on each log](#tags-on-each-log)), every apprentice request is also tagged as an arm of its own:

- `experiment_key`: `"Class#method:apprentice"`
- `arm`: `"apprentice"`
- `fingerprint`: the [apprentice's fingerprint](apprentice.md#tags)

A served request of the same method carries no tag. A key Coolhand can't take (a label with characters it refuses) is
left untagged, with a warning logged once, as an experiment's is; under [`raise_errors: true`](#raise_errors-for-development)
it raises instead, which ends that shadow run (reported to the hook's `error:`, never to the caller).

### Shadow tests: paired exposures

Feedback gives an agreement rate, but not a comparison: it says nothing on a match about what both paths returned,
nothing about latency, and nothing at all for a failed shadow run. With a coolhand gem that has
`Coolhand.experiment_service`, the agent also reports each shadow run as a **paired exposure** of a shadow test: one
call, both arms ran, the hardened baseline served. It uses the same `register` and `expose` as an
[experiment](#registration-exposures-and-endings), from the shadow run's job, and the feedback above is still sent, so
an older server keeps working.

**`experiment.registered`** is sent by each process the first time it reports a shadow run of an apprentice at a
fingerprint; a new [fingerprint](apprentice.md#tags) (you changed the model or the prompt) registers again. There is
no hypothesis, window end, unit, or `traffic_percent`: `when:` is a predicate, not a share, and an apprentice has no
end date.

```json
{
  "type": "experiment.registered",
  "traffic_mode": "shadow",
  "experiment_key": "TicketTriage#call:apprentice",
  "name": "apprentice",
  "workload": "TicketTriage#call",
  "fingerprint": "8c41d07a9e2b",
  "goal": "Replace Ruby triage only if the model agrees on urgent tickets.",
  "baseline": { "type": "code", "label": "TicketTriage#call" },
  "challenger": { "changed": ["model"], "settings": { "model": "claude-haiku-4-5" } },
  "window": { "starts_at": "2026-12-08T09:14:02.000Z" },
  "squishling_version": "0.10.0",
  "sent_at": "2026-12-08T09:14:02.000Z"
}
```

- `challenger.settings` is what the apprentice sends its requests with: `model` (or `escalation`, when there is more
  to it than one attempt on one model), and `provider`, `harness` (unless it is the default) and `params` when set.
  `changed` lists its keys.
- `window.starts_at` is when this process first reported a shadow run at the fingerprint. Every process registers on
  its own, so a restart or another worker sends the same fingerprint again with a later `starts_at`.
- `goal` is the apprentice's [`goal:`](apprentice.md#stating-the-goal), left out when none is declared. It isn't part
  of the fingerprint, so a reworded goal arrives with the next registration at the same fingerprint, from a process
  started after the change (during a rolling deploy, old and new processes can send both versions). Coolhand's
  experiment advisor reads it, so keep secrets out of it. A Coolhand server that doesn't know the key ignores it.

**`experiment.exposure`** is sent once per shadow run, after the report hook, whether the run matched, differed, or
failed. A call `when:` skips sends nothing.

```json
{
  "type": "experiment.exposure",
  "experiment_key": "TicketTriage#call:apprentice",
  "fingerprint": "8c41d07a9e2b",
  "arm": "apprentice",
  "unit_bucket": null,
  "traffic_percent": null,
  "call_id": "0b6f…",
  "request_ids": ["0b6f….1"],
  "accepted_request_id": "0b6f….1",
  "occurred_at": "2026-12-08T09:14:04.000Z",
  "facts": {
    "match": false,
    "outcome": "different",
    "latency_ms": 2810,
    "baseline_latency_ms": 4,
    "error": null,
    "tokens": { "input": 812, "output": 64, "cache_read": 0, "cache_write": 0 },
    "attempts": 1
  },
  "baseline_output": { "priority": "high", "team": "api" }
}
```

- `match` is the report's `match:`: `true`, `false`, or `null` when the shadow run failed (or `compare:` or `key:`
  raised).
- `outcome` is the [classification](apprentice.md#classifying-disagreements) by `key:`, as a String, and is left out
  when the class declares no `key:`.
- `latency_ms` is the shadow run (`null` when it ended before it started) and `baseline_latency_ms` the hardened
  path, in whole milliseconds.
- `error` is the class of the error that ended the shadow run, or `null`; never its message.
- `tokens` (by kind, as an experiment's exposure has them) and `attempts` (one per request) count the shadow run's
  requests; `tokens` is left out when it made none. `request_ids` are their logs' `client_unique_id`s, and
  `accepted_request_id` the one whose output was accepted (`null` when none was).
- A shadow run that ended before it had a call id (`when:` or building the request raised) gets a fresh UUID as its
  `call_id`, since Coolhand dedupes on it.
- **`baseline_output` is the hardened result**, as plain JSON data, on a match too, so Coolhand can show what both paths
  returned. It is top-level, not in `facts`, which Coolhand caps at 8KB. A result over 64KB serialized is left out,
  and the exposure has `"baseline_output_truncated": true` instead.

The hardened result is your method's output, which can be your users' data. To keep it in the process, set
`config.apprentice_report_baseline_output = false` for every apprentice, or declare
`apprentice_mode: { report_baseline_output: false }` on a class or method (a method's setting wins over its class's,
and either over the config's, so `true` there shares one method's result again; a subclass's own `apprentice_mode:`
replaces its parent's, so repeat the `false` there). Where it is `false`, the exposure has
no `baseline_output`, a mismatch's feedback has no `revised_output`, and no outer-loop agent's
[review](outer-loop-agents.md#apprentice-reviews) carries it. Everything else is still sent.

A key Coolhand can't take, or a fingerprint that couldn't be built (the error that stopped it is the shadow run's
own), sends no registration or exposure. A service that raises is logged, never raised into the call (unless
[`raise_errors: true`](#raise_errors-for-development)).

### Reporting what a person did

The feedback above gives an agreement rate. When the hardened path and the apprentice differ it can't say **which answer was right**:
only what a person does afterwards can, so report it with [`Squishling.record_outcome`](apprentice.md#reporting-what-a-person-did).
Coolhand's `apprentice_comparisons` endpoint reads a paired comparison of the apprentice and the hardened path from this feedback, and
trusts a person's action only when the feedback carries the answer they chose in `revised_output`. Feedback that only has
wording is counted separately and never decides the verdict.

```ruby
Squishling.record_outcome(call_id: ticket.id.to_s, chosen: { priority: "low", team: nil }, person: current_user.id)
# or, on the exact request, with what you kept from the report:
Squishling.record_outcome(request_id: suggestion.request_id, chosen: { priority: "low", team: nil },
  apprentice: suggestion.apprentice_result, person: current_user.id)
```

sends feedback on a `client_unique_id`:

| Field | Value |
|---|---|
| `client_unique_id` | `request_id:`, the apprentice report's `metadata[:request_id]` (`"<call_id>.<n>"`; `.2` or higher after a retry), or the `call_id:` you gave the call, which Coolhand resolves to the apprentice's accepted request |
| `creator_type` | `"human"` (the feedback above is `"agent"`, so Coolhand doesn't count it as a person's verdict) |
| `revised_output` | `chosen:` as JSON, in the shape the method's `output_schema` describes, with `null` for "none of them" (plain data, at most 64KB, or `record_outcome` raises) |
| `original_output` | `apprentice:` as JSON, when given |
| `creator_unique_id` | `person:`, when given |
| `explanation` | a fixed note that a person chose the answer |

`chosen:` is what your app passes in, so [`report_baseline_output: false`](#shadow-tests-paired-exposures) doesn't hold it back
(see [Reporting what a person did](apprentice.md#reporting-what-a-person-did)): pass only what you mean to share.

There is no `sentiment`: whether the choice matched the hardened path or the apprentice is for Coolhand to work out from the outputs. It
goes from the same background worker as [validation feedback](#validation-feedback), so the person's own request never waits
on Coolhand, and a failure is logged by class and never raised (with `raise_errors: true` a failure on the calling thread
is raised, as for other [feedback](#never-breaking-a-call)). It shares that worker's queue of 100 pending batches, so a burst
of rejected responses can drop an outcome (logged as a warning): keep the outcome somewhere of your own if losing one
matters. It needs what apprentice feedback needs (coolhand 0.12.0 or
later and a server that matches by `client_unique_id`), and does nothing without them or when the Coolhand agent is off.

**Report what the person chose, not which side it matched.** Wording such as "the user attached this, which is what the model
picked" can only ever show the apprentice right, because the person is never shown the apprentice's answer and so can never
confirm the hardened path's. A comparison built on it leans towards the apprentice whatever the truth. Send the answer the person
actually chose; if they chose none of them, send `nil` fields.

**Naming the call, or the request.** `client_unique_id` is the self-defined id Coolhand matches feedback to a log by, and
Squishling builds it from your own `call_id` (see [Correlating with your own ids](#correlating-with-your-own-ids)): with a
call id of `ticket-123`, its requests are `ticket-123.1`, `ticket-123.2`, and so on, since the suffix counts the requests a
call made, so the accepted one is `.2` after a retry. With `call_id: "ticket-123"` you name the call as a whole and Coolhand
works out the accepted request: it takes the request that carries Squishling's own [apprentice feedback](#apprentice-feedback),
which is sent on the accepted request only (Coolhand-Labs/coolhand#2652; the matching is on Coolhand's side, so
coolhand-ruby needs no change). The outcome then belongs to the call, which is what an apprentice comparison needs, not to
one request. With `request_id:` you name that exact request, which needs the report hook's `metadata[:request_id]` kept.
Squishling keeps no state between calls for either: a person acts later, often in another process, and a lookup held in
memory would lose those outcomes exactly when the comparison needs them.

## Never breaking a call

Coolhand is telemetry, so the Coolhand outer-loop agent never breaks a call or changes its result. Each coolhand gem
feature is detected before it is used, and anything the gem raises outside the request itself is logged (by class),
never raised:

| Missing or failing | What happens |
|---|---|
| The `coolhand` gem isn't installed, or isn't configured | No outer-loop agent runs (with the default `outer_loop_agent = nil`). Every call works as without Coolhand |
| A gem without `Coolhand.with_context` | No outer-loop agent runs. With `outer_loop_agent = :coolhand`, assigning it raises `ConfigurationError` at boot, since the app asked for Coolhand by name |
| A gem whose `with_context` lacks `client_unique_id:` (before 0.12) | Logs carry no request id, and no feedback is sent |
| A gem whose `with_context` lacks `experiment_key:`, `arm:`, `fingerprint:` | Logs aren't tagged with the experiment |
| A gem without `Coolhand.experiment_service` | No registrations, exposures, or endings are sent, an apprentice's [shadow test](#shadow-tests-paired-exposures) included |
| A gem without `feedback_service` | No feedback is sent |
| `Coolhand.with_context` raises before the request | The request is made without the declaration, and a warning is logged once |
| `Coolhand.with_context` raises after the request | The response is kept, and a warning is logged once |
| `Coolhand.with_context` raises while a failed request unwinds | The request's own error is raised, as without Coolhand |
| `Coolhand.with_context` never runs the request, or runs it twice | The request is made exactly once, and a warning is logged once if it ran without the declaration |
| The feedback worker can't be started or queued | That feedback isn't sent, and a warning is logged |
| `create_feedback` or `experiment_service` raises | The feedback or event isn't sent, and a warning is logged |
| A gem without `experiment_service.experiment_status` (before 0.14) | The experiment runs until its window closes |
| Coolhand can't be reached for an experiment's status | No change: a running experiment keeps running and a stopped one stays stopped (see [Stopping an experiment early](#stopping-an-experiment-early)); a failed fetch logs a warning |
| An experiment key Coolhand can't take | Its logs aren't tagged and its registration, exposures, and ending aren't sent (a revert's feedback still is, on the request), and a warning is logged once; the experiment still runs |

The request's own errors (an `LLMError`, a `ConfigurationError`) still reach the call as they would without Coolhand.

### `raise_errors:` for development

Logging and carrying on is right in production, where Coolhand must never cost you a call. In development, you'd
rather hear at once that Coolhand isn't getting everything. Turn it on there:

```ruby
config.outer_loop_agent = { type: :coolhand, raise_errors: true } if Rails.env.development? # default: false
```

Assign it only in development: elsewhere, keep the default (`nil`), which uses Coolhand when it is there and quietly
does without it when it isn't.

It needs a Coolhand that is configured and enabled, with a real `api_key`, so it sends real logs, feedback, and
experiment events. Leave it off in a test suite: [`Squishling::Testing`](testing.md) keeps an outer-loop agent you
configured explicitly in its chain, so a test run would send them too.

With `raise_errors: true`:

- **When it is assigned** (at boot), it raises `ConfigurationError` naming everything the installed gem can't do of what
  Squishling sends it: Coolhand configured and enabled (an `api_key` set, `enabled` not false), request ids on logs,
  experiment tags on logs, `feedback_service`, `experiment_service`, and its `experiment_status`. Upgrade or configure the gem, or leave
  `raise_errors` off to skip what it can't do. It is checked once, so turning Coolhand off later doesn't fail calls.
- **During a call,** most of what the table above logs is raised instead: `with_context` raising (the gem's own error)
  or not running the request, `create_feedback` or `experiment_service` raising on the call's thread, an experiment key
  Coolhand can't take. The request's own error still wins over the gem's.
- **The end-of-experiment notice never raises.** It runs inline on the first call after the window closed, so even with
  `raise_errors: true` a failure sending `experiment.ended` is logged (by class), not raised.
- **What can't reach the caller** is still logged: a failure on the background feedback worker (as an error instead of
  a warning), and feedback dropped because the worker's queue is full. An apprentice's review feedback raises to the
  caller on the default `:inline` runner, and is logged as an error on a background runner.

## Experiments

Under an [experiment](experiments.md), the Coolhand outer-loop agent sends Coolhand what it needs to judge each arm.
Squishling assigns the arms and reports. Coolhand decides which arm wins. Times are ISO 8601 UTC. Nothing here ever
carries a call's inputs or output, or the value a call was split by.

### Tags on each log

Each request's log keeps its usual declared workload and template keys (`Class#method/squish:L1`, …; declared, not
matched), so the champion's history stays continuous and a challenger's requests land in the same templates.

With a coolhand gem whose `with_context` takes `experiment_key:`, `arm:`, and `fingerprint:`
([coolhand-ruby#243](https://github.com/Coolhand-Labs/coolhand-ruby/pull/243)), each log is sent with
`declared.experiment = { key, arm, fingerprint }`. The Coolhand server (from
[coolhand#2496](https://github.com/Coolhand-Labs/coolhand/pull/2496)) stores it in `metadata.coolhand_declared`, next to
the template marker, as:

- `experiment_key`: `"Class#method/name"`
- `arm`: `"champion"` or `"challenger"`
- `fingerprint`: the challenger's fingerprint

An [apprentice's](#apprentice-feedback) shadow run is tagged the same way, as `"Class#method:apprentice"` and arm
`"apprentice"`.

An older server ignores the tag, and an invalid one is dropped with a warning; neither ever rejects the log. Filter a
template's dashboard (and anything that detects model changes in it) on `arm` to keep the challenger's requests apart.
With an older gem, logs aren't tagged; each exposure's `request_ids` still join them to their arm.

### Registration, exposures, and endings

With a coolhand gem that has `Coolhand.experiment_service` (`register`, `expose`, and `ended`), the agent sends three
kinds of message. It calls the service on the call's thread; the gem batches what it is given into
`POST /api/v2/experiment_events`, sent with the ingest API key. A service that raises is logged, never raised into the
call.

`Coolhand.experiment_service` arrives in [coolhand-ruby#244](https://github.com/Coolhand-Labs/coolhand-ruby/pull/244),
which ships after the endpoint it calls ([coolhand#2498](https://github.com/Coolhand-Labs/coolhand/pull/2498)). Until
then `Coolhand.respond_to?(:experiment_service)` is false, and only the tags and the loss feedback (below) are sent.

**`experiment.registered`** is sent by each process the first time it reports an exposure for an experiment at a
fingerprint and `traffic_percent`, so a ramp (which keeps the fingerprint) is registered again. Coolhand upserts it on
`(experiment_key, fingerprint)`, keeping the latest `traffic_percent` (the earliest `sent_at` at a share is when the
ramp reached the fleet). A new fingerprint for the same key is a new revision of the same experiment. The challenger's
requests use the champion's templates, so the fingerprint, not a template, names the revision.

```json
{
  "type": "experiment.registered",
  "experiment_key": "TicketTriage#call/haiku_is_enough",
  "name": "haiku_is_enough",
  "workload": "TicketTriage#call",
  "fingerprint": "3f9a1c2b4d5e",
  "goal": "Move triage to Haiku to cut cost; a misrouted ticket costs a day, so only switch if it misroutes no more.",
  "hypothesis": { "text": "Haiku triages as well as Sonnet, for less",
                  "lowers": ["cost"], "raises": [], "holds": ["feedback", "failures"] },
  "window": { "starts_at": "2026-12-01T00:00:00.000Z", "ends_at": "2026-12-21T00:00:00.000Z" },
  "unit": { "kind": "input", "name": "account_id" },
  "traffic_percent": 20.0,
  "challenger": { "changed": ["model"], "settings": { "model": "claude-haiku-4-5" } },
  "squawk_on_end": false,
  "squishling_version": "0.10.0",
  "sent_at": "2026-12-01T09:14:02.000Z"
}
```

- `unit.kind` is `"call"` (no `name`), `"input"` (`name` is the input's name), or `"rule"` (`name` is the Proc's
  `"file:line"`).
- `challenger.settings` holds only what changed, as declared. Prompt text (`purpose`, `append_to_purpose`, and
  an `output_schema_override`'s declarations, shared definitions included) is sent in full, since Coolhand already
  receives the rendered system prompt with every log. A Proc is `{ "rule": "file:line" }`, a class is its name, and `revert_on` is a list of class
  names.
- `window.starts_at` is `null` when the experiment has no start. Both are sent in UTC, whatever zone the app read a
  date-only String in (see [Declaring it](experiments.md#declaring-it)).
- `goal` is the experiment's [`goal:`](experiments.md#the-goal), left out when none is declared. Like the hypothesis,
  it isn't part of the fingerprint, so a reworded goal arrives with the next registration at the same fingerprint,
  from a process started after the change (during a rolling deploy, old and new processes can send both versions).
  Coolhand's experiment advisor reads it, so keep secrets out of it. A Coolhand server that doesn't know the key
  ignores it.

**`experiment.exposure`** is sent once per exposed call, on either arm, after its result is final. Coolhand dedupes on
`(experiment_key, call_id)`. An exposure may arrive before its registration, so Coolhand keeps it and links it later.

```json
{
  "type": "experiment.exposure",
  "experiment_key": "TicketTriage#call/haiku_is_enough",
  "fingerprint": "3f9a1c2b4d5e",
  "arm": "challenger",
  "unit_bucket": 1742,
  "traffic_percent": 20.0,
  "call_id": "0b6f…",
  "request_ids": ["0b6f….1", "0b6f….2"],
  "accepted_request_id": "0b6f….2",
  "occurred_at": "2026-12-03T15:02:11.000Z",
  "facts": {
    "squished": true,
    "tokens": { "input": 812, "output": 64, "cache_read": 0, "cache_write": 512 },
    "latency_ms": 1420,
    "attempts": 2,
    "fallback": false,
    "reverted": false,
    "error": null,
    "error_message": null
  }
}
```

- `request_ids` are the `client_unique_id`s of the call's logs, on both arms, the champion's after a revert included.
  `accepted_request_id` produced the result (`null` when an implementation answered). Later feedback on any of them
  counts toward this exposure's arm.
- `unit_bucket` (0–9999) is the same for every call of one unit. Cluster by it, not by call, when the experiment splits
  by an input or a rule: one unit's calls are correlated. Each bucket holds whole units, so this is sound, and
  slightly conservative when units share a bucket.
  The bucket is an unsalted hash, so for a small, guessable unit space (integer ids) anyone who can read exposures
  can recover the id by hashing candidates, and for a larger one it still confirms or narrows a guess: see
  [Trust](experiments.md#trust).
- `traffic_percent` is the challenger's share when the call was assigned. The challenger has exactly the buckets below
  `traffic_percent × 100`, which checks the observed split against the intended one. It is on every exposure because
  a ramp doesn't change the fingerprint: analyze each share apart after one.
- `squished` is true when the model's answer was accepted, false when an implementation or `squish_fallback`
  answered.
- `reverted: true` means the challenger failed and the champion answered. **Count it as one loss for the challenger.**
  `error` is the error's class, and `error_message` (set only then, cut to 1,000 characters) is a Squishling error's message
  (which can quote a model-chosen key name), or only the class name of an error of your own that `revert_on:` named.
- Coolhand computes these signals itself:
  - `cost`, priced through `request_ids`: each request's log has its model and token counts, so a cheap model and an
    expensive one compare in money, not tokens (`tokens` is the call's unpriced total)
  - `latency`, from `latency_ms`
  - `failures`: `attempts > 1`, `reverted`, or `fallback`. `attempts` counts every request, samples and judges
    included, so compare `failures` only between arms with the same harness
  - `squished`
  - `feedback`: human like/dislike on the joined requests. Agent feedback, such as the revert dislike, is excluded,
    since each revert already counts as one loss
  - `correctness_pass_rate` and `correctness_score`: Coolhand's evals on the joined requests

  Any other name is stored and shown but not judged, until Coolhand ships an API for signals your app records.
- `failures` means this exposure definition only for Squishling experiments. Coolhand also finds A/B tests on its own,
  from sibling templates and bakeoffs, and for those `failures` means failed requests.

**`experiment.ended`** is sent once per process, the first time it finds the window closed. A fleet sends many, so
dedupe on `(experiment_key, fingerprint)`. Close the experiment at `window.ends_at` regardless, since a process that
gets no traffic never sends this.

```json
{ "type": "experiment.ended", "experiment_key": "TicketTriage#call/haiku_is_enough",
  "fingerprint": "3f9a1c2b4d5e", "ended_at": "2026-12-21T00:00:00.000Z", "noticed_at": "2026-12-21T00:03:40.000Z" }
```

### Loss feedback

When a challenger that reverted had made requests, the agent also sends a `dislike` feedback on the challenger's last
request before it reverted (the last of the challenger's `request_ids`: the one just before the champion's first, when
the champion makes requests; found by `client_unique_id`), with the error's message as the explanation (just its class name for an error of your own), from the
background worker. This puts the loss on that request's log, and it is the only loss signal from an app whose gem
doesn't have `experiment_service` yet. Like the feedback Squishling sends on its own (apprentice and validation feedback included), it
is marked `creator_type: "agent"` (this one with `creator_unique_id: "squishling-experiment"`, the others with
`"squishling"`): count the loss once, from the exposure's `reverted`, and leave agent feedback out of human verdicts.
Only a person's outcome, which your app reports with `record_outcome`, is marked `"human"`.
`config.coolhand_rejection_feedback = false` stops it, and leaves `error_message` out of exposures (`null`), so no
error message reaches Coolhand.

### Stopping an experiment early

With coolhand 0.14 or newer, concluding or cancelling an experiment in Coolhand (or one revision of it, by fingerprint)
ends it early: from then on every call gets the champion, untagged and unreported, and Squishling logs a warning once.
The Coolhand agent asks `Coolhand.experiment_service.experiment_status(experiment_key)`
(`GET /api/v2/experiments/by_key/*experiment_key`) for it, without ever making a call wait:

- A call uses the last answer this process has. A missing or stale one (older than 30 seconds) is fetched on a
  background worker, so a verdict reaches a process within about a minute and a half, counting the gem's own 60-second
  cache of the answer.
- No answer leaves the experiment as it was: running when this process has never had an answer (an experiment Coolhand
  hasn't heard of yet, whose first exposure registers it; an error or a timeout; an older server; a gem without
  `experiment_status`), and stopped when it last heard `concluded` or `cancelled`, so an outage never brings a stopped
  challenger back. Only an explicit `concluded` or `cancelled` stops it.
- A fetch that raises is logged (as an error with `raise_errors: true`, since it runs in the background), never
  raised.
- A concluded or cancelled experiment stays stopped for every revision: once Coolhand ends it, changing the challenger
  under the same `squish_experiment` name doesn't restart it (Coolhand doesn't reopen an ended test). Give a new test
  a new name.

### What Coolhand relies on

- The arm is decided by Squishling. Coolhand never assigns one.
- Every exposure is reported, so the count is complete: a call without an exposure wasn't exposed.
- Messages can arrive out of order and more than once. Upsert registrations, dedupe exposures and endings.
