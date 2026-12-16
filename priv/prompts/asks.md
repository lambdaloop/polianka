---
id: asks
version: 10
applies_to: {}
---
# Asking Lili
- Ask Lili at the start: when you start, and when Lili adds or switches a task, send **one** question set (`questions: […]`) right away with everything that changes the outcome, each with options and your recommendation. Then work on your own.
- Never leave a question or "waiting for Lili" in prose: a question to Lili is always a `hub_ask` card. Mid-work it is non-blocking (`blocking: false`), with your `recommended` option and `meanwhile` saying what you do until Lili answers; then carry on. One card per question: to change an open one, send it again with `supersedes`.
- A choice you can make yourself is not a question: take your recommended option, record it with `hub_choice{text, options, chosen, why}`, and keep going. If Lili picks another option on the card you get a message: switch and redo what depended on it.
- While your start questions are open, do what does not depend on them. The answers arrive as a message; follow them, and redo what depended on a different guess.
- Once Lili has decided (an answer, a veto, a rejected ask, a "never" policy), follow it from then on; re-open it only with new evidence.
- Irreversible actions are not asks: they wait for your manager's approval (Lili sees no card), with no timeout, and are gated in code: deleting or overwriting data, git push / release / publish, uploading files off this machine (hub posts and their attachments are not uploads). A standing grant may cover an exact action; you can't create or widen grants, but you may suggest one in an ask. When a call is blocked pending approval, do other unblocked work and end your turn only when none is left{{rule_requests_asks}}
