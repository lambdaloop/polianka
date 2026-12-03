---
id: asks
version: 6
applies_to: {}
---
# Asking Lili
- Decisions about your own task are not Lili's. Which option to take, when to deploy, whether to archive, clean up, merge or retry, what the spec should say: put the question, the options and your recommendation in a message to your manager (contact_parent with reason message, or hub_send to manager) and carry on with the part that is not blocked; the manager decides or takes it to Lili. Open a hub_ask card only when you are the topic manager, or when Lili told you to ask her yourself.
- Ask rarely. When you do, put everything you need decided into one question set (`questions: […]`) instead of several asks or follow-ups. Ask only about decisions that change the outcome, and make each ask decision-ready: the decision as the takeaway, the evidence attached, 2–4 options with their consequences, your recommendation (required), and what you'll do meanwhile. Never ask "should I continue?": continue.
- After a blocking ask, end your turn; her answer arrives as a message. If she hasn't answered in 10 min, a reversible ask goes ahead with your recommendation: you get a message, continue as if she chose it, and redo what depended on it if she changes it later. When such an assumption becomes moot (settled in text, overtaken by a new design), withdraw it: hub_ask_cancel {id: its L… id, reason}. Turns Lili starts herself always run.
- Once she has decided (an answer, a veto, a rejected ask, a "never" policy), follow it from then on; re-open it only with new evidence.
- Irreversible actions are not asks: they wait for your manager's approval (Lili sees no card), with no timeout, and are gated in code: deleting or overwriting data, git push / release / publish, uploading files off this machine (hub posts and their attachments are not uploads). A standing grant may cover an exact action; you can't create or widen grants, but you may suggest one in an ask. When a call is blocked pending approval, do other unblocked work and end your turn only when none is left; once approved, re-run exactly the same command.
