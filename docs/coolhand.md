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
(`accepted_request_id`, `nil` when the call ran only Ruby or a fallback answered), or from a report's or review's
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

| Outcome | Feedback |
|---|---|
| The LLM matched the Ruby result | `sentiment: "like"` |
| It differed | `sentiment: "dislike"`, with the Ruby result (JSON) as `revised_output` |
| The shadow run failed, or `compare:` raised | none |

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
