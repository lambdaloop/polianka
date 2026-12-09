defmodule Polianka.Broker.Land do
  @moduledoc """
  What happens around an own-branch merge (`Polianka.Broker.AutoRun`, `git merge --ff-only polianka/wt/...`) so that
  nobody has to poll `main` or wait for a human.

  The gate stamp names one commit. When other branches land first, `main` moves on and `--ff-only` refuses the
  stamped commit. The escalation, each level only for what the one before could not do:

    1. **The broker fixes it.** The branch is rebased onto the new `main` (clean rebase only, hooks off, inside the
       same sandbox as any broker run), `scripts/gate.sh` runs on the rebased tip, and only a PASS stamp for exactly
       that tip lets the same `--ff-only` merge run again. Never a force, never a merge commit; at most
       two rebases if `main` moves again meanwhile. A conflict aborts the rebase and leaves the branch as it was.
    2. **The session gets ONE message** for what is left (a conflict, a red gate, a dirty tree, any other git refusal):
       the reason, the stamped sha, the new main sha, and "rebase and re-run gate.sh". On an automatic success it
       gets one message too, saying what the broker did and the sha that landed.
    3. **The manager** is woken only when the session did not act within `:land_nudge_ms` (default 10 min), or the
       same branch failed three times. Before that it only sees muted lines (`land.event`, no wake words).
    4. Lili only gets what the manager cannot fix.

  Every step is a `land.event` (`stamped`, `not_ff`, `restamped`, `landed`, `stopped`, `stuck`) with a one
  line `text`. `Polianka.Broker.Glue` hands it to the topic manager as a line; only `stuck` wakes it.

  `settle/3` runs in the broker's run process, so a long gate never blocks the broker. Its `ctx`:
  `%{emit: (type, map -> any), sh: (argv, cwd, paths, timeout_ms -> {code, output}), auto: bool, gate_ms: ms,
  merge_ms: ms}`; `sh` is the sandboxed runner (tests pass a plain one).
  """

  alias Polianka.Broker.AutoRun
  alias Polianka.Worktrees.Git

  @max_rebases 2
  @stuck_after 3

  @doc "True for a request the broker ran as the bounded own-branch merge."
  def own_merge?(rec), do: is_map(rec) and rec["approver"] == "auto: own_merge"

  @doc "Called before the merge runs: one muted `stamped` line for the manager."
  def started(rec, ctx) do
    with true <- own_merge?(rec),
         {:ok, t} <- AutoRun.target(rec),
         {:ok, tip} <- tip(t),
         {:ok, main} <- head(t) do
      event(
        ctx,
        rec,
        t,
        "stamped",
        %{stamped: tip, main: main},
        "land: #{t.branch} stamped #{s10(tip)}, merging into main #{s10(main)}"
      )
    end

    :ok
  end

  @doc """
  After the merge ran with `res` (`%{exit, output_tail, ms}`): report it, and when `main` moved repair it.
  Returns `res` (the final merge's result) with `:land` (a map for the record) and, when the session needs a custom
  message, `:text`.
  """
  def settle(rec, res, ctx) do
    with true <- own_merge?(rec),
         {:ok, t} <- AutoRun.target(rec),
         {:ok, tip} <- tip(t) do
      loop(rec, res, t, %{first: tip, tip: tip, rebases: 0}, ctx)
    else
      _ -> res
    end
  end

  # ------------------------------------------------------------------ the merge ran

  defp loop(rec, %{exit: 0} = res, t, st, ctx) do
    sha = ok_or(head(t), st.tip)

    event(
      ctx,
      rec,
      t,
      "landed",
      %{stamped: st.first, main: sha, sha: sha},
      "land: #{t.branch} landed on main at #{s10(sha)}. It is deployable: hub_action deploy #{s10(sha)}."
    )

    land = %{"state" => "landed", "sha" => sha, "stamped" => st.first, "rebases" => st.rebases}

    if st.rebases > 0 do
      text =
        "land of #{t.branch}: main moved after your gate (stamped #{st.first}, main #{st.main}), so the broker rebased your " <>
          "branch onto main, re-ran the gate (PASS) and landed #{sha}. Nothing to do; your branch is now at #{sha}."

      res |> Map.put(:land, land) |> Map.put(:text, text)
    else
      Map.put(res, :land, land)
    end
  end

  defp loop(rec, res, t, st, ctx) do
    main = ok_or(head(t), "unknown")
    st = Map.put(st, :main, main)

    cond do
      ff_able?(t, st.tip, main) ->
        stop(rec, res, t, st, ctx, "git refused the merge: #{last_line(res.output_tail)}")

      not ctx.auto ->
        stop(rec, res, t, st, ctx, "main moved, so the stamped commit is no longer a fast-forward of it")

      st.rebases >= @max_rebases ->
        stop(rec, res, t, st, ctx, "main moved again while the broker was re-running the gate (#{st.rebases} rebases)")

      true ->
        if st.rebases == 0 do
          event(
            ctx,
            rec,
            t,
            "not_ff",
            %{stamped: st.first, main: main},
            "land: #{t.branch} stamp #{s10(st.first)} is not a fast-forward of main #{s10(main)} (main moved); rebasing and re-running the gate"
          )
        end

        case restamp(t, main, ctx) do
          {:ok, new} ->
            event(
              ctx,
              rec,
              t,
              "restamped",
              %{stamped: new, main: main},
              "land: #{t.branch} rebased onto main #{s10(main)}, gate PASS at #{s10(new)}; merging again"
            )

            {code, out} = ctx.sh.(rec["argv"], rec["cwd"], rec["paths"] || [], ctx.merge_ms)
            loop(rec, %{exit: code, output_tail: out, ms: res[:ms]}, t, %{st | tip: new, rebases: st.rebases + 1}, ctx)

          {:conflict, files} ->
            stop(
              rec,
              res,
              t,
              st,
              ctx,
              "main moved and the auto-rebase hit conflicts in #{Enum.join(files, ", ")} (rebase aborted, your branch is unchanged)"
            )

          {:red, tail} ->
            stop(
              rec,
              res,
              t,
              st,
              ctx,
              "the branch was rebased onto main but the gate is red:\n#{tail}\nthe branch is now rebased and unstamped"
            )

          {:dirty} ->
            stop(rec, res, t, st, ctx, "main moved and the worktree has uncommitted changes, so it was not rebased")

          {:other, tail} ->
            stop(rec, res, t, st, ctx, "main moved and the auto-rebase could not run: #{tail}")
        end
    end
  end

  # level 2: ONE message for the session; the manager only sees a muted line
  defp stop(rec, res, t, st, ctx, reason) do
    main = st.main

    text =
      "land of #{t.branch} not done: #{reason}.\nStamped #{st.first}, main is now #{main}. " <>
        "Rebase onto main and re-run scripts/gate.sh, then ask for the merge again (git merge --ff-only #{t.branch})."

    event(
      ctx,
      rec,
      t,
      "stopped",
      %{stamped: st.first, main: main},
      "land: #{t.branch} stopped (#{short(reason)}); stamped #{s10(st.first)}, main #{s10(main)}. The session was told to rebase and re-run gate.sh."
    )

    land = %{"state" => "failed", "reason" => reason, "stamped" => st.first, "main" => main, "rebases" => st.rebases}
    res |> Map.put(:land, land) |> Map.put(:text, text)
  end

  # ------------------------------------------------------------------ the repair

  defp restamp(t, main, ctx) do
    paths = [t.tree, Path.join(t.main, ".git")]

    with {:clean, true} <- {:clean, clean?(t.tree)},
         {:rebase, {0, _}} <-
           {:rebase, ctx.sh.(["git", "-c", "core.hooksPath=/dev/null", "rebase", main], t.tree, paths, 120_000)} do
      gate(t, ctx)
    else
      {:clean, false} ->
        {:dirty}

      {:rebase, {_, out}} ->
        files = conflicts(t.tree)
        ctx.sh.(["git", "rebase", "--abort"], t.tree, paths, 60_000)
        if files == [], do: {:other, last_line(out)}, else: {:conflict, files}
    end
  end

  defp gate(t, ctx) do
    {code, out} = ctx.sh.(["bash", "scripts/gate.sh"], t.tree, gate_paths(t), ctx.gate_ms)

    with 0 <- code,
         {:ok, new} <- tip(t),
         {:ok, %{"commit" => ^new, "result" => "PASS"}} <- AutoRun.stamp(t.tree) do
      {:ok, new}
    else
      _ -> {:red, out |> String.split("\n", trim: true) |> Enum.take(-12) |> Enum.join("\n")}
    end
  end

  defp gate_paths(t) do
    links = for n <- ~w(tmp deps _build), {:ok, l} <- [File.read_link(Path.join(t.tree, n))], do: Path.expand(l, t.tree)
    Enum.uniq([t.tree, Path.join(t.main, ".git"), System.tmp_dir!() | links])
  end

  defp clean?(tree) do
    match?({:ok, ""}, git(tree, ["status", "--porcelain", "--untracked-files=no"]))
  end

  defp conflicts(tree) do
    case git(tree, ["diff", "--name-only", "--diff-filter=U"]) do
      {:ok, out} -> String.split(out, "\n", trim: true)
      _ -> []
    end
  end

  # ------------------------------------------------------------------ level 3

  @doc """
  The nudge timer fired for a failed land: true when the branch still is not on main (the session did not act),
  so the manager must hear of it.
  """
  def unresolved?(rec) do
    with true <- own_merge?(rec),
         %{"state" => "failed", "nudged" => nudged} when nudged != true <-
           Map.put_new(rec["land"] || %{}, "nudged", false),
         {:ok, t} <- AutoRun.target(rec),
         {:ok, tip} <- tip(t),
         {:ok, main} <- head(t) do
      not merged?(t, tip, main)
    else
      _ -> false
    end
  end

  @doc "How many failed lands of this session and branch the records hold (a loop of failures wakes the manager)."
  def failures(recs, rec) do
    Enum.count(Map.values(recs), fn r ->
      r["session"] == rec["session"] and r["argv"] == rec["argv"] and get_in(r, ["land", "state"]) == "failed"
    end)
  end

  def stuck_after, do: @stuck_after

  @doc "The one wake line for the manager: names, stamped sha, new main sha, what to do."
  def stuck_event(rec, why, ctx) do
    with {:ok, t} <- AutoRun.target(rec) do
      land = rec["land"] || %{}
      main = ok_or(head(t), land["main"] || "unknown")
      stamped = land["stamped"] || "unknown"

      text =
        "land failed and needs the manager: #{t.branch} (#{Path.basename(t.tree)}) #{why}. Stamped #{s10(stamped)}, main is now #{s10(main)}; " <>
          "last reason: #{short(land["reason"] || "unknown")}. Look at scripts/lands.py, nudge the session to rebase and re-run gate.sh, or approve/retry."

      event(ctx, rec, t, "stuck", %{stamped: stamped, main: main}, text)
    end

    :ok
  end

  # ------------------------------------------------------------------ git

  # only `stuck` may wake the manager: manager_line wakes on these words, so raw git output is defanged
  @wake_words ~r/fail|reject|not run|error|denied|timed out/i

  defp event(ctx, rec, t, state, extra, text) do
    text = if state == "stuck", do: text, else: Regex.replace(@wake_words, text, "fault")

    ctx.emit.(
      "land.event",
      Map.merge(
        %{session: rec["session"], request: rec["id"], branch: t.branch, state: state, text: "[polianka] " <> text},
        extra
      )
    )
  end

  defp tip(t), do: git(t.main, ["rev-parse", "--verify", "-q", "refs/heads/" <> t.branch])
  defp head(t), do: git(t.main, ["rev-parse", "--verify", "-q", "HEAD"])

  # main is an ancestor of the branch tip: git can fast-forward main to it
  defp ff_able?(t, tip, main), do: match?({:ok, _}, Git.run(t.main, ["merge-base", "--is-ancestor", main, tip]))

  # the branch tip is on main already
  defp merged?(t, tip, main), do: match?({:ok, _}, Git.run(t.main, ["merge-base", "--is-ancestor", tip, main]))

  defp git(dir, args) do
    case Git.run(dir, args) do
      {:ok, out} -> {:ok, String.trim(out)}
      _ -> :error
    end
  end

  defp ok_or({:ok, v}, _default), do: v
  defp ok_or(_, default), do: default

  defp s10(sha), do: String.slice(to_string(sha), 0, 10)

  defp short(s) do
    s |> String.split("\n", parts: 2) |> hd() |> String.slice(0, 140)
  end

  defp last_line(s) do
    s |> to_string() |> String.split("\n", trim: true) |> List.last() |> Kernel.||("no output")
  end
end
