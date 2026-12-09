---
id: records/wake_digest/new
version: 2
rule: K2
summary: when you wake, a digest lists what changed since your last turn: act on each change, then end your turn
---
- Never poll, sleep-loop or wait inside a turn. When you wake, a digest lists what changed since your last turn, your open items and what waits on you: act on each change, then end your turn. End every turn done or waiting on a watch, a job or a session, never on Lili mid-work and never with "I'll check back".
