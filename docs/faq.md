# FAQ

Short answers to the questions people ask most. Each links to the page with more detail.

## Is Polianka the same thing as jcode?

Not quite. **jcode** is the coding agent and its terminal interface. **Polianka** is the hub around
it: it runs many topics and sessions, and adds approvals, claims, watches, and a web view. You use
jcode inside a Polianka topic. See [what is Polianka](what-is-polianka.md).

## Do I have to approve everything a session does?

No. Most work is **quiet**: editing code, local commits, creating files. You only see a card for
risky things, like deleting existing data, publishing, pushing, or running outside the sandbox. See
[access and approvals](access-and-approvals.md).

## What happens if I do not answer a card?

A reversible card (a question, a job submission) goes ahead after about 10 minutes with the
recommended option, and you can still change it. An irreversible action (delete data, publish,
upload) keeps waiting until you answer. See [questions and answers](questions-and-answers.md).

## Can a session delete my data without asking?

No. Deleting or overwriting existing data always needs approval, and a backup is made first.
Creating and appending new files is quiet. See [access and approvals](access-and-approvals.md).

## Where do I see what is waiting for me?

The **Needs** page (`/needs`) lists every card waiting for an answer. The **Inbox** (`/inbox`) shows
the log and the routine things the manager handled for you.

## How do I start work?

Run `pjcode` in the folder you want to work on. It opens that folder's topic and attaches you to its
manager. See [first 10 minutes](first-10-minutes.md).

## How do I stop everything in a topic?

Run `pjcode close` (or `pjcode leave`). It stops every session in the topic. Next time you open it,
the work resumes on the current build. See [topics and sessions](topics-and-sessions.md).

## Will a restart lose my work?

No. Sessions run detached and reattach after a restart. For about a minute the UI is degraded while
things reconnect. See [when things look stuck](when-things-look-stuck.md).

## How do I change the model or effort?

Ask the manager in plain words ("use Opus for this"), or use the model picker in the TUI. See
[models and effort](models-and-effort.md).

## How much does it cost?

The topic's **cost** page shows token use and cost by model. Cached context is much cheaper than
fresh input. See [models and effort](models-and-effort.md).

## Can it use the cluster and GPUs?

Yes, with a jobs grant naming the cluster host and programs. Jobs are submitted through the broker
and watched until they finish; GPUs work. See [cluster jobs](cluster-jobs.md).

## What is the difference between a claim and a note?

A **claim** is a finding with evidence (a figure or table) and a label: observed, inferred, or
speculative. A **note** is a one-line observation with no evidence yet. See
[claims and reports](claims-and-reports.md).

## Can I trust a claim that says "verified"?

Only if it was actually run and links the output. These pages use **observed** for things checked
against real output, **inferred** for things reasoned but not run, and **speculative** for guesses.

## Where did the old engineering docs go?

They moved to `docs/internals/`, with a short pointer left at each old path. The user guide is the
pages at the top of `docs/`. See the [guide index](README.md).

## How do I read this on my phone?

The hub is served over HTTPS on your tailnet, and these pages use short headings and paragraphs.
Open the hub address your setup uses; there is no separate mobile app.

## Something looks stuck. What do I do?

Check the Needs page and the topic's watches first: most "stuck" sessions are waiting on a card or a
job. See [when things look stuck](when-things-look-stuck.md).