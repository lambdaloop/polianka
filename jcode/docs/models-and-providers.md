# Models and providers

A **provider** is the service that runs the model (Anthropic, OpenAI, OpenRouter,
Google, a local server, and so on). A **model** is the specific brain you talk to.
jcode can use many providers and switch between them without restarting.

## I want to sign in

In the TUI, run `/login` and pick a provider. From a shell:

```bash
jcode login claude
jcode login openai
```

Most providers open a browser to sign in. On a remote machine with no browser,
add `--no-browser` (also `--headless`): jcode prints a URL and asks you to paste
back the code. For OpenAI you can use `--device-code` instead.

To sign in to a second account for the same provider, add `--account <name>`:

```bash
jcode login claude --account work
```

## I want to pick a model

Run `/model` (or `/models`) in the TUI. Type to search, press Enter to select.
The picker can refresh the provider's model list, so new models show up without
a jcode update.

From a shell, choose at launch:

```bash
jcode --provider openrouter --model <model-id>
```

`--provider` (short `-p`) defaults to `auto`, which picks a provider you are
signed in to. `--model` (short `-m`) sets the model.

## I want to switch accounts

Run `/account` to choose among the accounts you have signed in to. In the picker,
`[` raises an account's priority and `]` lowers it; `Ctrl+R` restores the automatic
plan-based order.

Without leaving the chat, **Ctrl+Alt+J** cycles to the next saved account and
**Ctrl+Alt+K** to the previous one. Your draft is kept, and a running reply
finishes before the switch.

## I want to use a local model

jcode talks to local servers too. Sign in to `ollama` or `lmstudio` and pick one
of their models in `/model`. Nothing leaves your machine for those.

## I want to use Architect Inference

Architect Inference (<https://inference.ai.exchange>) is a built-in
OpenAI-compatible inference exchange. Sign in with an exchange API key:

```bash
jcode login architect
```

`architect.ai` and `architect-inference` are accepted aliases, and the
`ARCHITECT_API_KEY` environment variable is honored. The default model is
`deepseek-v4.1-flash-1214`, a low-cost DeepSeek Flash release served by several
providers on the exchange. Use `/model` to choose another model, including the
price-ranked `architect.auto:cheapest` router alias, `architect.auto` for
score-and-price routing or another axis such as `architect.auto:fastest`, or
`architect.free` for free models when offers are available.

By default jcode asks the exchange to minimize cost on every request:
`exchange.candidates.service_tier` is `standard` and
`exchange.rank` is `{kind: price}` with `latency_nanos_per_ms: 0`. Ranking on
price alone matters because the exchange normally adds a wait penalty for
predicted latency, which makes faster paid offers beat cheaper or free ones.
jcode also skips offers that promise a slow first token
(`exchange.limits.ttft_ms: 15000`), dropping 60-second first-token tail
deployments while keeping the sub-10-second offers that win on price. This
also covers exact model IDs such as `deepseek-v4.1-flash-1214`, which then
routes to the cheapest eligible standard offer, including free-promotion
offers while your plan's daily free-request allowance lasts.

Model-name ranking axes such as `architect.auto:fastest` and
`architect.auto:economy` conflict with an explicit price ranking, so jcode
omits the default `exchange.rank` for those aliases and lets the model name
choose the ranking. The cost-minimizing `architect.auto` and
`architect.auto:cheapest` aliases honor DeepSeek-style reasoning effort, so a
configured effort selects a reasoning-capable DeepSeek offer instead of the
cheapest non-reasoning model.

For the default `deepseek-v4.1-flash-1214` model only, jcode also caps the
published rates that may win: `exchange.limits.price` is
`{input_usd_per_mtok: 0.045, output_usd_per_mtok: 0.15}`. Architect's exchange
can rank a faster, pricier supplier ahead of cheaper offers for a buyer, and
this ceiling keeps cheap eligible offers (such as free promotions or
low-rate suppliers) in front while still allowing failover between them. Other
models do not get the ceiling so a premium model is never excluded.

Market prices move, so a hard ceiling can occasionally exclude every offer and
the exchange answers `no_eligible_offer`. When a refusal names a default that
jcode itself injected (`exchange.limits.price` for the default model,
`exchange.limits.ttft_ms`, or jcode's reasoning-drop provider exclusions),
jcode immediately retries once with those injected defaults removed, keeping
other routing fields such as `service_tier` and privacy requirements. Values
you set yourself through `JCODE_OPENAI_EXTRA_BODY` or a named profile are never
relaxed.

jcode does not set `min_tps` by default: it is judged against the requested
output bound (`max_tokens`), so it rejects small-output requests. If you want a
different price ceiling for the default model, a budget ceiling on every
model, or a throughput floor, set it yourself through
`JCODE_OPENAI_EXTRA_BODY` (or `extra_body` in a named provider config); your
values override the built-in defaults per key:

```bash
JCODE_OPENAI_EXTRA_BODY='{"exchange":{"limits":{"price":{"input_usd_per_mtok":0.03,"output_usd_per_mtok":0.1},"min_tps":100}}}'
```

Prices are in USD per million tokens. Set `exchange.limits.ttft_ms` to `null`
to remove the built-in first-token filter, `exchange.candidates.service_tier`
to `flex` for slower but cheaper offers, or
`exchange.rank.latency_nanos_per_ms` back to `200` to trade cost for speed. A
top-level `service_tier` field is honored instead of the built-in candidate
tier.

jcode also defaults to zero-data-retention offers: `exchange.privacy` is
`{retention: "none", requirements: {require: ["zero_retention"]}}`. Offers
whose provider makes no zero-retention claim are filtered out. Set
`exchange.privacy.requirements.checked_only` to `true` to accept only
reviewer-checked claims, or set `exchange.privacy.retention` to `allowed` to
opt out of the ZDR default entirely.

If you call many times per day, compare plans: paid plans raise the daily
free-request allowance (Lite 2,000, Plus 10,000, Pro 100,000) and add a monthly
discount. Above the free-request allowance, promoted offers still work at a
small floor fee per million tokens.

The exchange's public `GET /v1/models` catalog is discovered at
startup and on model-list refresh, so new chat model IDs appear without a jcode
update. Image, video, embedding, speech, and transcription entries are filtered
out because they cannot serve chat completions. See the
[quickstart](https://architect.co/inference/docs/quickstart) for API details.

## I want to add an OpenAI-compatible endpoint

Any service that speaks the OpenAI API can be added as `openai-compatible`:

```bash
jcode login openai-compatible --api-base https://your-host/v1 --api-key-env YOUR_KEY_VAR
```

`--api-base` is the endpoint URL. `--api-key-env` names an environment variable
holding the key (or pass `--api-key` directly). Then check it works:

```bash
jcode provider-doctor openai-compatible --tier catalog
```

`provider-doctor` runs a ladder of checks and points at the first failure:

- `offline`: no key, no spend. Checks the wiring only.
- `catalog` (default): uses your key, costs almost nothing. Fetches the live
  model list.
- `full`: uses your key and spends a little balance. Runs a real chat, streaming
  and a tool call.

It exits non-zero if the chosen tier did not fully pass. Add `--model <id>` to
pin a model, or `--json` for machine-readable output.

## I want to know what a model costs

In the TUI the status line and `/model` show usage. From a shell, `jcode usage`
reports it (`--json` for raw numbers). In the hub, each topic has a cost page; see
[models and effort](../../docs/models-and-effort.md) for the lab's defaults and
how effort levels change cost.

## Next

- [Using the TUI](using-the-tui.md): the everyday commands.
- [Troubleshooting](troubleshooting.md): sign-in and provider problems.
- [Provider doctor reference](PROVIDER_DOCTOR.md): every check in detail.
