# Using the jcode TUI

jcode is a coding agent you talk to in your terminal. You type a request in
plain language; it reads your code, makes changes, runs commands, and shows you
what it did. This page is the everyday guide.

In this lab you usually start jcode through `pjcode`, which adds the hub and its
approvals. See the [hub guide](../../docs/README.md) for that. This page is about
jcode itself.

## I want to start a session

Run `jcode` in your project folder:

```bash
cd /path/to/your/project
jcode
```

The first run walks you through signing in to a model provider. After that you
get a chat: type a request and press Enter.

To work in a different folder without `cd`, use `jcode --cwd /path/to/project`.

## I want to ask it to do something

Type what you want and press **Enter** to send. Be specific: name the file, say
what should change, and say how you will know it worked.

- **Enter** sends your message.
- **Shift+Enter** starts a new line without sending. On some terminals this needs
  a one-time fix: run `/terminal-setup`.

You can ask it to explain code, fix a bug, write a test, run a command, or search
the project. It shows each step as it goes.

## I want to know what is on screen

The main area is the conversation. The input box is at the bottom. A status line
shows the current model, account, and usage. Side panels can open next to the
chat to show a document or a diff.

Type `/help` (or `/commands`) at any time to list what you can do.

## I want to use the common commands

Commands start with `/`. The ones you will reach for most:

| Command | What it does |
| --- | --- |
| `/help` | List commands and keys. |
| `/model` | Pick the model (search, select, refresh the list). |
| `/account` | Pick which signed-in account to use. |
| `/login` | Sign in to a provider. |
| `/resume` | Pick up an earlier session. |
| `/save` | Bookmark this session so it is easy to find. |
| `/memory` | See and edit what jcode remembers. |
| `/compact` | Summarize the conversation to free up space. |
| `/git` | Show git status (`/git status`). |
| `/config` | Open settings (`/config edit`). |
| `/colors` | Change the colors. |
| `/keys` | Check for keyboard shortcuts that clash with your terminal. |
| `/terminal-setup` | Fix Shift+Enter and other terminal quirks. |

## I want to switch models or accounts

Run `/model` to open the model picker: type to search, press Enter to select.
Run `/account` to choose among the accounts you have signed in to.

You can also cycle accounts without leaving the chat: **Ctrl+Alt+J** for the next
saved account, **Ctrl+Alt+K** for the previous one. Your draft message is kept.
If a reply is still running, the switch waits until it finishes.

For what each model is good at and how to add a provider, see
[models and providers](models-and-providers.md).

## I want to pick up where I left off

Run `/resume` (also `/session` or `/sessions`) to open the session picker.

- **Enter** resumes the session in this terminal.
- **Ctrl+Enter** opens it in a new terminal.
- **Esc** closes the picker.

Use `/save` to bookmark a session you want to come back to, and `/unsave` to
remove the bookmark. From a shell you can also run `jcode --resume` to list
sessions, or `jcode --resume <id>` to open one directly.

## I want to make it look and feel right

- `/colors` lists the color roles. Set one with `/colors <role> <#rrggbb>`, or
  build a whole palette from one color with `/colors generate <#rrggbb>`.
  Changes apply immediately. `/colors reset` goes back to the defaults.
- `/keys` reports shortcuts that clash with your terminal or OS. `/keys refresh`
  rescans after you change a binding.
- `/config edit` opens the settings file. Settings live in `~/.jcode/config.toml`.

## I want to run one request without the TUI

For a single question or a script, use `run`:

```bash
jcode run "explain what this project does"
```

Add `--json` or `--ndjson` for machine-readable output. Run `jcode --help` to see
every flag and subcommand.

## Next

- [Models and providers](models-and-providers.md): choose a model, sign in, add a
  provider.
- [Troubleshooting](troubleshooting.md): what to do when something looks wrong.
- [Docs index](README.md): the rest of the guide and the engineering reference.