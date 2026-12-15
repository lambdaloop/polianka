# Troubleshooting

Quick fixes for the things that most often look wrong. Each section is a symptom
and what to do. If you are in the hub (pjcode), also see
[when things look stuck](../../docs/when-things-look-stuck.md).

## "jcode: command not found"

The launcher is not on your `PATH`. On Unix it lives at `~/.local/bin/jcode`, and
`~/.local/bin` must come before `~/.cargo/bin`. Check with `which jcode`. If it is
missing, reinstall:

```bash
curl -fsSL https://jcode.sh/install | bash
```

Then open a new terminal so the `PATH` change takes effect.

## Sign-in fails, or no browser opens

On a remote machine there is no browser to open. Use the headless flow:

```bash
jcode login claude --no-browser
```

jcode prints a URL; open it on any device, then paste the code back. For OpenAI,
`--device-code` is an alternative. Make sure the provider name is one jcode knows
(`jcode login --help` lists them).

## A model is missing, or the provider errors

- In `/model`, refresh the provider's list so new models appear.
- Check the provider end to end:

  ```bash
  jcode provider-doctor openrouter --tier catalog
  ```

  It points at the first failing check and the next step. `--tier full` also runs
  a real chat (it spends a little balance).
- For an OpenAI-compatible endpoint, confirm `--api-base` and that the key
  variable named by `--api-key-env` is set.

See [models and providers](models-and-providers.md).

## Shift+Enter sends instead of making a new line

Run `/terminal-setup`. It configures your terminal so Shift+Enter inserts a
newline. Under tmux you may also need extended keys enabled; `/terminal-setup`
handles the common cases. Details: [SHIFT_ENTER.md](SHIFT_ENTER.md).

## A keyboard shortcut does nothing

It probably clashes with your terminal or OS. Run `/keys` for a conflict report,
fix the binding it names, then `/keys refresh` to rescan. Details:
[KEYMAP_CONFLICTS.md](KEYMAP_CONFLICTS.md).

## The reply seems stuck

- Look at the status line: it shows whether a reply or a tool is still running.
- Type a new message to interrupt and redirect it; jcode folds your message in at
  a safe point.
- If the conversation is very long, run `/compact` to summarize it and free space.
- You can close the terminal and later `/resume` the session; the work is saved.

## Updates fail, or I want a different release

```bash
jcode update --channel stable     # the default, steady releases
jcode update --channel preview    # opt in to early builds
```

The choice is remembered. `jcode update` without `--channel` keeps your current
preference. Details: [UPDATE_CHANNELS.md](UPDATE_CHANNELS.md).

## The supervised server misbehaves

In this lab jcode usually runs under a supervisor. If it will not start or reload,
see [SUPERVISOR_RECOVERY.md](SUPERVISOR_RECOVERY.md) for the on/off switches and
the revert steps. jcode falls back to an unsupervised server if the supervised one
fails to start.

## Where are my settings?

`~/.jcode/config.toml`. Open it from the TUI with `/config edit`. Colors, keys,
the update channel and provider profiles all live there.

## Still stuck

- `jcode --help` lists every command and flag; `/help` lists TUI commands.
- Add `--trace` to a command for verbose output.
- Browse the [docs index](README.md).
- In the hub, ask the manager or see
  [when things look stuck](../../docs/when-things-look-stuck.md).