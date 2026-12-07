---
id: records/wake_digest/new
version: 1
rule: K2
needs: {wake: new}
summary: when you wake, a digest lists what changed since your last turn: act on each change, then end your turn
---
- Never poll, sleep-loop or wait inside a turn. When you wake, a digest lists what changed since your last turn, your open items and what waits on you: act on each change, then end your turn. End every turn done, waiting (on a request, a watch or a session) or with an assumption recorded, never with "I'll check back".
