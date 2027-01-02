# Examples

Live tests that run Squishling against real provider APIs using small, cheap models. Each provider script
configures a default escalation (its model, with 2 attempts) and runs the same scenarios:

| Scenario | Exercises |
|---|---|
| an experiment serves both arms the same result type, and reports each exposure | `squish_experiment` with `split_by`: a champion and a challenger arm, each exposure told to an outer-loop agent |
| routing predicate sends unhardened input to the LLM | `squish_when`, DSL schema, nested typed results |
| routing predicate keeps a call on the hardened path | hardened path, `result(...)` |
| both paths return the same result class | the elastic contract |
| NotImplementedError falls back to the LLM with squish_context | `NotImplementedError` fallback, `squish`, per-method schema, opt-in context |
| raw JSON Schema hash output | raw strict JSON Schema |
| optional fields keep null (not mentioned) distinct from [] (none) | `optional` (nullable) fields, typed nullable objects |
| conditional (given) rules pass strict mode and are enforced locally | `given` conditionals kept out of the provider's strict schema, validated locally |
| squish_validate rejection escalates to a fresh chat on the next step | `squish_validate`, a two-step `escalation:`, the escalation message |
| squish! keeps well-formed input on the hardened path | `squish!` with no failure: the hardened path |
| squish! hands a failed Ruby parse to the LLM with the class source appended | `squish!` from a `rescue`, the error as context, `append_to_purpose` with the class source |
| squishsum accepts two agreeing samples and squawk reports each attempt | `harness: :squishsum` with a custom `compare:`, two concurrent samples, the `squawk` hook's output, `model`, and `usage` metadata from a real provider |
| judged_squishsum samples concurrently and a chat judge picks a candidate | `harness:` concurrent samples, `compare:`, a dedicated chat `judge:` |
| the model reads two images sent with the call, in order | `Squishling::Image` bytes (two solid-colour PNGs built in memory), the `attached_image` placeholders, image content parts through each adapter |
| the model reads a PNG passed as a Pathname, with no Image wrapper | a file passed as it is, read by its bytes |
| the model reads a PDF passed as a Tempfile | a PDF sent natively as a `Squishling::Document` through each adapter |
| cache: :system (the default) and cache: true (the whole request) both answer | the two cache scopes against a real provider |
| a cache_control param is refused by the RubyLLM adapter before any request | `Cache.check_params!` (not applicable to the OpenAI-compatible adapter, which passes params on) |
| code_fence: true answers, and squawk says whether the model fenced its reply | `code_fence:` on a class, and the `code_fence` squawk metadata flag (a strict-schema model usually replies bare, so the flag is `false` unless it fenced) |
| params the model rejects raise ConfigurationError, not the fallback | 400 handling, `squish_fallback` bypass |

Every scenario runs with generation params the model supports (`config.default_params`). Each script also
names params its model is known to reject:

| Script | Params used | Params expected to be rejected |
|---|---|---|
| `anthropic_example.rb` | `{ temperature: 0 }` | `{ thinking: { budget: 1024 }, temperature: 0 }` |
| `openai_example.rb` | `{ thinking: { effort: :low } }` | `{ temperature: 0.1 }` (reasoning model) |
| `openai_compatible_example.rb` | `{ thinking: { effort: :low } }` | `{ temperature: 0.1 }` (reasoning model) |

The scripts share `support/live_harness.rb`. `anthropic_example.rb` and `openai_example.rb` go through the RubyLLM
adapter; `openai_compatible_example.rb` runs the same scenarios through the OpenAI-compatible adapter (plain
`Net::HTTP`, no RubyLLM), against OpenAI by default or any endpoint via `--base-url` / `OPENAI_BASE_URL`. Each
script makes about 25 small requests, more if a model needs a retry.

The live scenarios use a chat judge only. A `type: :judgment` judge (a System One decision model such as Jev,
through the RubyLLM adapter's `RubyLLM.judge`) needs that provider's key and is covered by the offline specs in
`spec/harness_spec.rb` and `spec/squishling/adapters/ruby_llm_spec.rb`.

Failure handling (empty or malformed responses, provider errors, escalation, `squish_fallback`) is covered by the
offline specs in `spec/failure_handling_spec.rb`, `spec/escalation_spec.rb`, and `spec/contracts_spec.rb`, because a
live model can't be made to fail on demand.

## Coolhand outer-loop agent

`coolhand_example.rb` checks Squishling's [Coolhand outer-loop agent](../docs/coolhand.md) against the real `coolhand` gem
(0.9.0 or newer, the first with `Coolhand.with_context`; the experiment scenarios need 0.12 or newer, whose logs carry
request ids, and the bundle pins `~> 0.14`, the first with experiment tags, `experiment_service`, and
`experiment_status`) and real provider requests. It runs the same small
requests as the scripts above, but Coolhand's log requests go to a throwaway server on `127.0.0.1` instead of
coolhandlabs.com, so no Coolhand account is needed and each scenario can read back exactly what Coolhand received.

| Scenario | Exercises |
|---|---|
| a call is declared to Coolhand with no outer-loop agent configured | auto-detection: `reporter`, the `Class#method` workload and its purpose, the `squish:L1` template |
| an escalation declares each level as its own template | `squish:L1` and `squish:L2` after a `squish_validate` rejection |
| squishsum declares each sample, from the worker threads that make the requests | `sample:a` and `sample:b`, declared by an outer-loop agent that runs on the worker threads |
| a judge is declared as its own template | `judge`, alongside both samples |
| outer_loop_agent = false stops declaring, and Coolhand still captures the call | opting out |
| a custom outer-loop agent gets the request's token usage, and replaces Coolhand's | `OuterLoopAgent::Usage` from a real provider |
| a challenger's request reaches Coolhand with its id, tagged if the gem can | an experiment's request logged with its `client_unique_id`, and its `declared.experiment` tag on a gem whose `with_context` takes `experiment_key:`/`arm:`/`fingerprint:` (none on an older gem) |
| a challenger that reverts sends Coolhand its loss as agent feedback | a challenger whose `validate:` rule rejects every answer reverts; its loss arrives as a `dislike` with `creator_type: "agent"` on its own logged request, and experiment events reach Coolhand when the gem has `experiment_service` |
| raise_errors: true checks, when assigned, what the installed gem can do | `{ type: :coolhand, raise_errors: true }` refuses a gem missing a feature Squishling sends, naming each, and takes a gem that has them all |

The capture server records Coolhand's logs, feedback, and experiment events. The experiment scenarios work out from
the gem itself (not from the agent they test) whether it takes experiment tags and has `experiment_service`: with
coolhand 0.14 they check the `declared.experiment` tag on the logged request, that experiment events reach Coolhand, and
that `raise_errors: true` takes the gem; with an older gem they check that an experiment's logs go untagged, that no
events are sent, and that `raise_errors: true` names each missing experiment feature.

It takes `--provider openai` (default) or `--provider anthropic`, plus the usual `--api-key` and `--model`, and makes
about 13 small requests. Like the other scripts, it expects the model to answer validly and the samples to agree, so a
retry or a disagreement reports as a failure.

## Experiments

`experiments_example.rb` runs [`squish_experiment`](../docs/experiments.md) end to end against a real provider. An
outer-loop agent records what Squishling tells it (each request's `Call`, each exposure, each window's end), and the
assertions read only that, never the model's wording.

| Scenario | Exercises |
|---|---|
| split_by keeps each unit on one arm, and both arms return the same result class | `split_by`, a prompt challenger (`append_to_purpose:`), stable assignment, real token counts and latency on each exposure, request tags, squawk's `arm:` |
| a challenger's narrower enum is the one its answer is held to | `output_schema_override` redeclaring an enum: the request with the challenger's schema succeeds, and its answer stays inside the narrower enum |
| a squishsum challenger's two samples are counted on its exposure | a `harness:` challenger: two sample requests on one exposure |
| squish: true sends the model a call the champion answers on the hardened path | `squish: true`: the champion's hardened result and the challenger's model result, the same result class |
| a failing challenger reverts to the champion, which asks the model | `implementation:` and `revert_on:`: `reverted`, the error's class and message, squawk's `rescued:` |
| the kill switch and a closed window send every call to the champion, unreported | `config.experiments_enabled = false`, a window that has ended, `experiment_ended`, and `squawk_on_end:` |

It takes `--provider openai` (default) or `--provider anthropic`, plus `--api-key` and `--model`, and makes about 13
small requests. `Squishling::Testing.with_challenger`/`with_champion` put a call on one arm where a scenario needs it.

## API keys

Each script resolves its key in this order:

1. `--api-key KEY`
2. the provider's env var
3. otherwise it **exits 1**. A missing key is a failure, not a skip.

| Script | Env var | Default model |
|---|---|---|
| `anthropic_example.rb` | `ANTHROPIC_API_KEY` | `claude-haiku-4-5-20251001` |
| `openai_example.rb` | `OPENAI_API_KEY` | `gpt-6-luna` |
| `coolhand_example.rb` | `OPENAI_API_KEY`, or `ANTHROPIC_API_KEY` with `--provider anthropic` | `gpt-6-luna`, or `claude-haiku-4-5-20251001` |
| `experiments_example.rb` | `OPENAI_API_KEY`, or `ANTHROPIC_API_KEY` with `--provider anthropic` | `gpt-6-luna`, or `claude-haiku-4-5-20251001` |

## Running

`bin/live-examples` runs every script here concurrently and prints one `PASS` / `NOKEY` / `FAIL` line each, with a
log per script in `tmp/live-examples/`. It exits non-zero unless all pass. Provider keys usually live in `~/.zshrc`,
which a non-interactive shell (an agent's tool shell, say) never sources, so it re-runs itself under `zsh -ic`; set
`SQUISHLING_EXAMPLES_NO_ZSH=1` to use the current environment as-is.

```bash
bin/live-examples
```

Or run one script at a time:

```bash
bundle install
bundle exec ruby examples/anthropic_example.rb
bundle exec ruby examples/openai_example.rb
bundle exec ruby examples/coolhand_example.rb [--provider anthropic]
bundle exec ruby examples/experiments_example.rb [--provider anthropic]

# Overrides
bundle exec ruby examples/openai_example.rb --model gpt-5.6-luna
bundle exec ruby examples/anthropic_example.rb --api-key "$SOME_OTHER_KEY"
```

A script exits 0 only when every scenario passes. A model missing from RubyLLM's bundled registry (pass one with
`--model`) relies on Squishling's `provider:` support, which tells RubyLLM to assume the model exists.

These examples hit the network and cost real (if tiny) money. They aren't part of `bundle exec rspec`.
