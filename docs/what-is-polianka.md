# What Polianka is

Polianka is a hub for AI coding agents. You hand it a piece of work. It runs agents that do the
work, keeps a record of everything they did, and shows you the few things that need your decision.
You do not babysit a chat window: the agents keep working when you close your laptop.

It is built for researchers who run code, analyze data, and write things up, with agents doing the
repetitive parts.

## Five words

- **Hub.** The service that keeps everything: the record of what happened, the web pages you read,
  and the rules about what agents may do. It runs on one machine and is always on.
- **Topic.** One piece of work, opened from a folder. "Rewrite the docs" is a topic. "Train the
  model" is another. Each topic has its own agents and its own pages.
- **Session.** One agent run inside a topic. A topic starts with one session, the manager, and the
  manager can start more sessions to help.
- **Manager.** The first session in a topic. You talk to it. It plans the work, starts helper
  sessions, and brings you the decisions only you can make.
- **jcode / pjcode.** jcode is the agent itself (the program that reads, writes, and runs code).
  `pjcode` is the short command that opens a topic and puts you in front of its manager.

## Two ways to look at the same work

**The terminal (TUI).** Run `pjcode` in a folder. You get jcode's text interface attached to the
topic's manager. Type requests in plain words. This is where you start work.

**The web hub.** Open the hub in a browser, on your desk or your phone. It shows every topic and
session, what each one found, and what is waiting for you. This is where you check in and answer
questions. Both views read the same record, so they always agree.

A session page looks like this, at desktop width and on a phone:

![Session page at desktop width](readme/session-main-pane.png)

![Session page on a phone](readme/session-phone.png)

## What happens while you are away

Agents run as background processes, detached from the hub. If the hub restarts, or you close your
terminal, running work is not interrupted. When you come back, the pages show what happened while
you were gone, and any question an agent asked is still waiting for you.

## Next

- New here? Read [Your first 10 minutes](first-10-minutes.md).
- Want the details of topics and sessions? Read [Topics and sessions](topics-and-sessions.md).
- Curious how it is built under the hood? That is engineering notes:
  [architecture](architecture.md).