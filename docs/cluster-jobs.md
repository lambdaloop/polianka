# Cluster jobs

Sessions can run work on your compute cluster (LSF or Slurm) and watch it until it finishes. This
page explains how that is allowed, how a job is submitted, and how you see its progress.

## Why a job needs a grant

By default a session's sandbox blocks job submission: the cluster's submit commands (`bsub` for LSF,
`sbatch` for Slurm) cannot run inside it. This is deliberate, so a session does not spend cluster
time without you knowing.

To let a topic submit jobs, it needs a **jobs grant**: a cluster login host plus the programs it may
run there. For example:

```
login2: bsub bjobs bkill bpeek
```

That allows submitting (`bsub`), checking (`bjobs`), killing (`bkill`), and peeking at output
(`bpeek`) on `login2`. A grant of `*` allows any job program. Once the grant exists, matching job
commands run at once, with no card each time.

## I want to let a topic run jobs

Ask the manager: "This topic needs to submit jobs on login2." The manager raises one card naming the
host and programs. Approve it (once, or for this topic). If the topic already has a job grant that
covers the request, the manager can approve it itself and you see a muted line.

An unanswered job card goes ahead after about 10 minutes, because submitting a job is reversible
(you can kill it).

## How a job is submitted

The session asks to run the exact submit command through the hub's broker, which runs it on the
cluster host with the grant. You get back a job id. Nothing is hidden: the command, the host, and
the result are recorded.

GPUs work: the broker makes the real devices visible to the job, so CUDA and similar libraries run
normally.

## How a job is watched

The session arms a **watch** on the job id. The hub checks the cluster (over SSH, running `bjobs`)
on a timer, so the session does not sit polling. The watch:

- shows progress and an ETA when the job reports them,
- wakes the session when the job finishes or fails,
- flags a job that stalls or runs past its deadline.

You see the watch on the topic's watches page, with its state and progress.

## I want to see my running jobs

Open the topic's **watches** page. Each job watch shows its state, progress, ETA, and last check.
When it finishes, the session wakes, reads the output, and writes a claim with the result.

## I want to stop a job

Ask the manager or the session to kill it (`bkill` on LSF, the equivalent on Slurm). With a job
grant that covers killing, it runs at once.

## Next

- [Access and approvals](access-and-approvals.md): grants and the Access panel.
- [When things look stuck](when-things-look-stuck.md): telling a running job from a stuck session.
- Engineering detail: [access](internals/access.md) (rule 5, jobs).