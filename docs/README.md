# Using Polianka

Polianka is a hub for AI coding agents. You open a **topic** from a folder, a manager agent runs it,
and the agents it starts do the work while a web page shows what needs you. These pages are for the
people who use it every day, and for someone new joining. Start at the top and read only what you need.

New to all of this? Read [What Polianka is](what-is-polianka.md), then [Your first 10 minutes](first-10-minutes.md).

## The guide

| Page | Read it when you want to… |
|---|---|
| [What Polianka is](what-is-polianka.md) | get the picture: topics, sessions, the manager, the web page |
| [Your first 10 minutes](first-10-minutes.md) | open your first topic and watch it work |
| [Topics and sessions](topics-and-sessions.md) | open, close, and reopen work; understand what a session is |
| [The manager](the-manager.md) | know what the manager does and how to steer it |
| [Questions and answers](questions-and-answers.md) | answer the cards agents send you, and ask your own |
| [Access and approvals](access-and-approvals.md) | understand what agents may do alone and what waits for you |
| [Claims and reports](claims-and-reports.md) | read what an agent found and how its report is built |
| [Models and effort](models-and-effort.md) | pick the model and how hard it thinks |
| [Cluster jobs](cluster-jobs.md) | run work on the compute cluster and watch it |
| [When things look stuck](when-things-look-stuck.md) | fix a session that seems frozen, gone, or wrong |
| [Glossary](glossary.md) | look up a word you keep seeing |
| [FAQ](faq.md) | get a short answer to a common question |

## The agent itself

The agents run on **jcode**, a terminal coding agent. Its own guide lives next door:
[jcode](../jcode/README.md) and [using the jcode TUI](../jcode/docs/using-the-tui.md).

## For builders

- [Architecture](architecture.md): how the node, topics, events, and sessions fit together.
- [Config reference](config.md): every config key, generated from the code.
- [Internals](internals/): the engineering notes (access, approvals, deploy, debugging, testing, and more),
  kept for people changing the system. Each old `docs/<name>.md` link still lands on a short pointer to its new home.

Rules for agents working in this repo are in [AGENTS.md](../AGENTS.md).