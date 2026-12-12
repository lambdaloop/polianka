---
id: records/wake_digest/new
version: 4
rule: K2
summary: when you wake, a digest lists what changed since your last turn: act on each change, then end your turn; a promise to act later is not a wait
---
- Never poll, sleep-loop or wait inside a turn. When you wake, a digest lists what changed since your last turn, your open items and what waits on you: act on each change, then end your turn. End every turn done or waiting on a watch, a job or a session, never on Lili mid-work and never with "I'll check back".
- A promise is not a wait. Never end a turn on "I'll do X next" or "I'll merge once they report" with nothing armed: do the next step now, or arm the watch, await or schedule that will wake you, then end the turn. Never end a turn on a question in prose: file it with hub_ask (non-blocking mid-work) and say what you do meanwhile.
