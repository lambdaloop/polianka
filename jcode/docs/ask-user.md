# Interactive questions (`ask_user`)

`ask_user` lets the model put questions to the person driving the session and
wait for the answers before continuing. It is modeled on Antigravity's
`ask_question` tool: one call can carry several questions, each with optional
multiple-choice options and a multi-select flag, and the user may pick options,
type a free-form answer, or skip a question.

The tool is registered in the base registry, so standalone Jcode (no polianka
hub) advertises it out of the box. The description instructs the model to ask
only when it is blocked on a decision, preference, or missing detail only the
user can supply.

## Input and output

The model-visible input is an object with these properties:

| Field | Type | Required | Meaning |
| --- | --- | --- | --- |
| `questions` | array | yes | One or more questions, in the order to ask them |
| `intent` | string | yes | Standard shared tool UI label |

Each question object:

| Field | Type | Required | Meaning |
| --- | --- | --- | --- |
| `question` | string | yes | Prompt text. Must not be blank |
| `options` | array | no | Choices, each `{ "label": string, "id": string? }` |
| `multi_select` | boolean | no | Allow picking more than one option (alias `is_multi_select`) |

Options without an `id` get the positional id `"1"`, `"2"`, …. Unknown
properties are rejected at every level. `multi_select` without options is
rejected, since there would be nothing to toggle.

The tool renders the answer block for the model as:

```text
User answered:
1. Which database?
   answer: Postgres
2. Which features?
   answer: Auth, Billing
3. Anything else?
   answer: use the existing schema
```

A skipped question reads `answer: (skipped)`.

## Wire flow

The prompt rides the existing stdin-request channel rather than a new request:

- `StdinInputRequest.questions` (`crates/jcode-tool-core`) carries the
  `AskUserQuestion` list. An empty list means the legacy shell-stdin prompt;
  a non-empty list means a structured question prompt whose response channel
  carries JSON-encoded `AskUserAnswer`s.
- `ServerEvent::StdinRequest.questions` (`crates/jcode-protocol`) forwards those
  questions to the client.
- `Request::StdinResponse.answers` returns one `AskUserAnswer` per question, with
  `selected_option_ids`, `write_in`, and `skipped`.

The shared types live in `crates/jcode-message-types/src/ask_user.rs`.

## Client gating

`ask_user` is always advertised by the registry; whether anyone can answer is a
client property. Clients that can render question prompts send
`supports_ask_user: true` in `Request::Subscribe` (the TUI does). Rust SDK
clients set `ConnectOptions.supports_ask_user`; the harness API bridge forwards
the flag from the client handshake. Everyone else defaults to false.

A client that never advertises the capability cannot answer, so the daemon's
stdin forwarder replies immediately with the `ask_user_unsupported` sentinel and
the tool fails fast with "the connected client cannot show interactive
questions. Ask the user in your final message instead." A headless `jcode run`
therefore never blocks the turn on a prompt it cannot show.

The stdin router is per connection, and creating a session wires it once. Any
later `Agent` swap on that connection (resume, clear, re-attach) re-points the
router at the current client, so a TUI that reconnects after a daemon reload can
still answer prompts. A turn already holding the agent lock keeps the old
router until the next turn starts on the new connection.

## Hub shadowing

When the polianka hub registers a tool named `hub_ask`, the built-in is
shadowed: `Registry::definitions` hides `ask_user` from the model and
`Registry::execute` refuses it with a message pointing at `hub_ask`. Removing
`hub_ask` restores the built-in. The check is stateless at the registry
lookup boundary, so no capability flag has to be recomputed.

## TUI prompt

`ServerEvent::StdinRequest` with questions starts a pending prompt in the TUI
(`crates/jcode-tui/src/tui/app/ask_user.rs`). The prompt renders as a rounded box
above the composer (`ui_inline.rs`): a header with the question counter and key
hint, a progress strip (`1✓  2●  3○`) when there is more than one question, the
question text, one row per option with a `❯` cursor and, for multi-select
questions, an `[x]`/`[ ]` checkbox, and a final `❯ ✎ Type your own answer` row
so a free-form answer is always available.

Typing happens inside the box, not in the composer: the write-in row shows the
text you type with a solid block caret (a reversed cell, the same block your
terminal paints for its own cursor), and the highlight jumps to that row as soon
as you start typing. The box uses the active theme's colours, so it follows
`theme` and `/colors` overrides: the question renders in the system-message
colour (bold) like other jcode notices, the highlighted row uses the picker
selection style, toggled/answered markers use the success colour, and upcoming
questions use the dim colour.

While it is active:

- `↑`/`↓` move the highlight over the options and the write-in row
- `←` returns to the previous question when the write-in caret is at position 0
- `Enter` selects the highlighted option, or sends the typed write-in when there
  is any text (multi-select requires at least one `Space` toggle first)
- `Space` toggles the highlighted option on multi-select questions, and inserts
  a space everywhere else
- `Home`/`End`, `←`/`→`, `Backspace`, and `Delete` edit the write-in text
- readline chords work on the write-in text: `Ctrl+A`/`Ctrl+E` jump to the
  ends, `Ctrl+B`/`Ctrl+F` and `Alt+←`/`Alt+→` move by word,
  `Ctrl+W`/`Alt+Backspace`/`Ctrl+Backspace` delete the word before the caret,
  `Alt+D`/`Ctrl+Delete` delete the word after it, `Ctrl+U`/`Ctrl+K` kill to the
  start/end of the answer, `Ctrl+H`/`Ctrl+D` delete a character, and `Ctrl+T`
  transposes characters (the last two at the end of the answer, as in readline)
- `Esc` skips the current question and advances
- `/cancel` typed in the write-in, or the whole answer list, skips the rest
- option numbers (`2`) and a comma/space list for multi-select (`1,3`) still
  work when the highlight is on an option row; typed text on the write-in row is
  always literal, so `2` there is submitted as the text "2"

Text typed in the composer (rather than the box) still counts as a write-in
answer for the current question. Multi-select answers keep the toggled options
and the write-in note together.

Stepping back with `←` restores that question's draft: its cursor row, toggled
options, typed text and caret all come back, so going forward again returns
what you had already typed for the next question. Errors leave the prompt armed
with the same question and its text intact.

Invalid input re-arms the prompt with the same question. The answers go back to
the daemon as `Request::StdinResponse` with `answers` populated.
