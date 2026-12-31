# Web search routing

`websearch` has one tool for the model and several ways to answer it. This is
how jcode picks, modeled on pi-web-access (`provider = "auto"`).

## Order

1. **Hosted search on a ChatGPT subscription.** When the active model is an
   OpenAI model on a ChatGPT login (not a Codex model, not an API key), the
   Responses request carries OpenAI's own `web_search` tool and the local
   `websearch` tool is not offered. pi-web-access tries OpenAI first in the
   same situation. This is `native_search = "auto"`.
2. **Exa** (`engine = "exa"`, the default). Keyless works (rate limited);
   put `EXA_API_KEY` in `~/.config/jcode/exa.env` to lift the limit.
3. **OpenAI hosted search as an engine.** If Exa fails or is empty and a
   usable OpenAI login exists (ChatGPT OAuth or `OPENAI_API_KEY`), the same query
   runs through OpenAI's `web_search` using that login. The result says
   which engine answered. This only applies while `fallback_engines` is empty,
   `engine` is `exa` and `native_search` is not `never`.
4. Anything else is explicit: `fallback_engines = ["anthropic", "deepseek", ...]`.
   jcode never falls back to DuckDuckGo or Bing on its own. When every engine
   fails the error names each one and what to configure.

Provider-hosted engines (`openai`, `anthropic`, `deepseek`) are only routed
when this machine has a usable login or key for them. A stored login the
provider already refused (an expired OpenAI/Claude session whose refresh token
was rejected) is not a credential: those engines are dropped from the route and
the result note says which engine was skipped and why, so a configured engine
never fails every query with 401. The same rule applies to the `fallback_engines`
list the error suggests and to the `engine` parameter's schema: they only name
hosted engines that have credentials.

## Per-call engine

The model may name an engine for one call with the tool's `engine` parameter
(`exa`, `anthropic`, `deepseek`, `duckduckgo`, `bing`, `kagi`, `searxng`,
`custom`). That engine runs alone: the configured route is not used, and its
fallbacks are not tried, because the caller chose it deliberately. The
parameter's schema only lists hosted engines this machine has credentials for,
and naming one without credentials is an error that says what to configure.
`native` is not selectable: provider-native search is chosen by config, not per
call.

## Engines

| engine | needs | notes |
|---|---|---|
| `exa` | nothing, or `EXA_API_KEY` | default; native recency and domain filters |
| `openai` | ChatGPT OAuth or OpenAI API key | one Responses call with `web_search`; model `openai_search_model` (default `gpt-5.6-luna`, then `gpt-5.4`) |
| `anthropic` | Claude OAuth or Anthropic API key | one Messages call with `web_search_20250305`; model `anthropic_search_model` (default Haiku 4.5); API keys bill about $10 per 1,000 searches |
| `deepseek` | DeepSeek key | standalone Search API, opt-in because it may bill |
| `duckduckgo`, `bing`, `kagi`, `searxng`, `custom` | see config | unchanged |

`openai` and `anthropic` return the model's answer first (no URL), then the
cited sources. `domains` and `recency` are passed as tool filters (domains) or
as a query hint (recency).

## Switches

* `native_search = "auto" | "always" | "never"` (env `JCODE_WEBSEARCH_NATIVE`).
  `always` is what `prefer_native = true` and `engine = "native"` mean:
  Anthropic and OpenAI hosted search for every provider that supports it.
  `never` also removes the OpenAI fallback.
* `prefer_native = false` is no longer an off switch (it is the default).
  Use `native_search = "never"` or `JCODE_WEBSEARCH_NATIVE=never`.
* Provider-hosted search for Anthropic stays opt-in (`always`) because it
  needs a first-party Anthropic backend and bills per search on API keys.
