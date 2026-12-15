# Models and effort

Two settings shape how a session thinks: the **model** (which AI it uses) and the **effort** (how
hard it thinks before answering). You can leave both at their defaults, or change them per task.

## The defaults

A session started without a model uses **Claude Haiku 5.5** at **xhigh** effort. That is a fast,
cheap model thinking carefully, which suits most day-to-day work.

The planned effort per model family:

| Model family | Default effort |
|---|---|
| Haiku 5.5 | xhigh |
| Sonnet 5.5 | high |
| Opus 5.5 | medium |

Effort levels run from `off` (no extra thinking) through `minimal`, `low`, `medium`, `high`, to
`xhigh` (the most). Higher effort means more careful reasoning, more time, and more tokens.

Short helper calls (thread titles, summaries) use a small Haiku model regardless, to keep them cheap.

## I want a stronger model for a hard task

Ask the manager in plain words:

```
Use Opus for the proof search, it needs careful reasoning.
Switch the builder to Sonnet high for this refactor.
```

The manager sets the model and effort when it starts a session, and can switch a running session's
model when it messages it. You can also switch your own model in the TUI's model picker.

Models are named by family (`haiku`, `sonnet`, `opus`) or by full id (`provider/id`, for example
`claude/claude-haiku-5-5`). New models appear in the picker without needing an update.

## I want to keep costs down

- Use the default Haiku for routine work; save Opus for the hard parts.
- Lower the effort for simple tasks (`low` or `medium`).
- Let the manager split work so cheap helper sessions do the repetitive parts.

## I want to see what a topic costs

Open the topic's **cost** page. It shows token use and cost by model. Prices are per million tokens
(input, output, and cached reads), so cached context is much cheaper than fresh input.

## Where the settings live

The defaults are config keys (`default_session_model`, `effort_defaults`, `thread_model`) settable
globally, per user, or per topic. The full list, with every key and its default, is the generated
[config reference](config.md). You rarely need to edit these by hand; asking the manager is enough.

## Next

- [The manager](the-manager.md): who starts sessions and sets their model.
- jcode's own model and provider guide: [models and providers](../jcode/docs/models-and-providers.md).
- Every config key: [config reference](config.md).