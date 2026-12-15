# Glossary

Plain one-line meanings for the words used across these pages and in the hub.

| Word | What it means |
|---|---|
| **jcode** | The coding agent and its terminal interface (TUI). Runs one conversation. |
| **Polianka / the hub** | The system that runs many topics and sessions, with approvals, claims, and watches. The web app is the hub. |
| **pjcode** | The command that opens a folder's topic on the hub and attaches the jcode TUI to its manager. |
| **Topic** | One piece of work, opened from a folder. Has a manager and the sessions it starts. |
| **Session** | One running agent in a topic. Detached, so it survives a restart and reattaches. |
| **Manager** | The session that coordinates a topic: starts other sessions, relays to you, handles routine cards. |
| **TUI** | The terminal user interface of jcode, where you type and read replies. |
| **Card / ask** | A question or approval waiting for your answer, shown on the Needs page. |
| **Quiet** | Allowed without a card (code edits, local commits, creating files). |
| **Muted line** | A low-key log line shown when the manager handles a routine card for you. |
| **Grant** | An approval that lets a session do something (write a path, run a job, use the network). |
| **Standing grant** | A "for this topic" approval, kept until you revoke it. No expiry. |
| **Irreversible** | Cannot be undone: deleting data, publishing, uploading. Always waits for approval. |
| **Access panel** | The list of a topic's grants, in topic settings, where you revoke them. |
| **Broker** | The hub component that runs approved commands outside the sandbox (jobs, pushes). |
| **Sandbox** | The restricted filesystem and network a session runs in. |
| **Worktree** | A separate copy of the repo a build edits, so it never touches the shared checkout. |
| **Claim** | A finding with evidence (a figure or table), labelled observed, inferred, or speculative. |
| **Note** | A one-line observation with no evidence yet. |
| **Report** | A session's living page: brief, approach, picture, answer line, and claims. |
| **Result** | An established claim, collected on the topic's results page. |
| **Ledger** | The topic's shared record of facts, agreements, and policies every session sees. |
| **Watch** | A timer that checks a job or file and wakes the session when it is done or fails. |
| **Presence** | A session is present if it checked in within about 20 seconds. |
| **Core node** | The part that owns data: the event store, the web app, tool calls. |
| **Edge node** | The part that owns processes: daemons, sandboxes, worktrees, the broker. |
| **Model** | Which AI a session uses (for example Haiku, Sonnet, Opus). |
| **Effort** | How hard a model thinks before answering, from off to xhigh. |
| **Thread** | A theme that groups sessions within a topic. |
| **Hot reload** | Swapping in new code without a full restart. |
| **Restart** | Stopping and starting the node; sessions reattach afterwards. |
| **Deploy** | Putting a commit from the main branch onto the running hub. |
| **Tailnet** | Your private Tailscale network; the hub is reachable over HTTPS on it. |
| **Internals** | The engineering notes, kept under `docs/internals/`, for people building the system. |

## Next

- [What is Polianka](what-is-polianka.md): the short overview.
- [FAQ](faq.md): common questions answered.