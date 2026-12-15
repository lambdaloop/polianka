# Questions and answers

Agents try not to interrupt you. When one needs a decision only you can make, it sends a **card**:
a short question with a few options and a recommendation. This page is about reading and answering
those cards, from your desk or your phone.

## Where you see them

- In the **TUI**, when you are talking to the session.
- Under **Needs** (`/needs`) in the web hub: everything waiting for you, across topics.
- In your **inbox** (`/inbox`): a running log, including the muted lines for things the manager
  decided on its own.

A card shows the question, the options (each with what it leads to), and which option the agent
recommends. Some cards let you type a free-text answer instead of picking.

## How to answer

Tap an option, or type your answer if the card allows it. That is it. The agent gets your answer and
continues. You can answer from your phone exactly as from your desk.

If a card asks several things at once, you answer them one at a time. You may be allowed to skip
some.

## What if I do not answer?

It depends on whether the decision can be undone:

- **Reversible** (a choice the agent can change later): after about 10 minutes with no answer, it
  goes ahead with its recommendation. The choice is recorded as an assumption, and you can still
  change it later; the agent then redoes what depended on it. Work does not stall while you sleep.
- **Irreversible** (deleting data, publishing, uploading): it keeps waiting. There is no timeout.
  Nothing happens until you approve.

A cluster-job approval card also goes ahead after about 10 minutes if you do not answer, because
submitting a job is reversible.

## "Once" or "for this topic"

Approval cards (for a push, an upload, a delete, a new host) offer two ways to say yes:

- **Once.** Allow just this one action.
- **For this topic.** Remember it as a standing grant. Later matching actions run without asking.
  A session that pushes ten times asks once.

Standing grants do not expire. They stay until you revoke them in the topic's Access panel. See
[Access and approvals](access-and-approvals.md).

## Who is waiting on whom

- **Waiting on you.** A card is open and needs your tap. It shows under Needs.
- **Waiting on manager.** A helper asked the manager something routine. The manager will answer; you
  do not need to do anything. If it sits too long, the manager is reminded.
- **Waiting on a job or another session.** The agent armed a watch and will wake when it finishes.
  This is normal, not stuck. See [When things look stuck](when-things-look-stuck.md).

## I want to change a decision I already made

Tell the manager (or the session) in plain words: "Actually, use option B instead." If the agent had
gone ahead with a recommendation you now disagree with, it switches and redoes the part that
depended on it.

## I want to see everything waiting for me

Open **Needs** (`/needs`). It lists the open cards across all your topics, newest first. Answer them
there, or open the topic to see the context.

## Next

[Access and approvals](access-and-approvals.md) explains what runs quietly and what needs a tap.