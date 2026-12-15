# Claims and reports

You do not have to read an agent's whole conversation to know what it did. Each session keeps a
short, living **report**, writes its findings as **claims** with evidence, and the topic collects the
established ones on a **results** page. This is what you read to check in.

## The report

Every session has a report page (open the session, then its report). It is built to be skimmed:

- **Brief.** One to three sentences: what this session is for and where it stands.
- **Approach.** What it is trying now, how, what it ruled out, and what is next.
- **Picture.** One image that shows where the work stands: a figure, a before/after, a screenshot,
  or a diagram. It is replaced as the work moves, so it always shows the current state.
- **Answer line.** The one to three claims that answer the session's question.
- **Claims, commits, and notes.** The findings, the code changes, and anything not done yet.

The report is the session's own view of its work. It is updated as it goes, not written once at the
end.

## Claims: findings with evidence

A **claim** is one or two plain sentences stating a result, with the number and the condition, plus
its evidence: a figure, a table, a video, or a file. For example: "Accuracy reached 91% on the
held-out set after filtering" with the table attached.

Claims are labeled by how they were reached:

- **observed** the agent ran it and looked at the output (with a link to the evidence).
- **inferred** drawn from what it read, not run directly.
- **speculative** a guess, not yet checked.

A negative result is a claim too: a hypothesis tested and ruled out, with the reason. When a claim
changes, the agent writes a new version that revises the old one, so you can see how a finding moved.

## Results: what the topic has established

The topic's **results** page collects the claims that answer its questions. This is the place to see
what is actually established, without opening every session. Each result cites the claims behind it.

## Choices

Sometimes an agent makes a reasonable decision on its own instead of asking. It records it as a
**choice**: the question, the options it weighed, and the one it picked and why. You can tap a
different option on the card; the agent then switches and redoes what depended on it.

## The ledger

The topic keeps a **ledger** of durable facts, agreements, and policies that every session shares. It
is the topic's long-term memory: things that should stay true across sessions and restarts. You can
read it on the topic's ledger page.

## I want to see what a session found

Open the session's report and read the answer line and the claims. Open a claim to see its evidence
(the figure or table). On a phone this is the same pages, narrower.

## I want to see what is established across the topic

Open the topic's results page. It lists the findings that answer the topic's questions, with their
evidence.

## A note on size

Attachments (figures, videos, files) are kept up to 10 MB each. A session shrinks a long video before
attaching it, so everything you see loads on a phone.

## Next

- [The manager](the-manager.md): who writes these and coordinates the work.
- [Questions and answers](questions-and-answers.md): the decisions that come to you.
- Engineering detail on the read model: [architecture](architecture.md).