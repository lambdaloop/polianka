defmodule Polianka.Records.Requests.Land do
  @moduledoc """
  Owner reconciler for `land` requests (issue 5; properties OneMergeEach, OneLive, LandsRecorded, NoLostLand).

  One runner owns a topic's lands (`node:<topic>`), so a land runs in one place. The step machine lives in the
  request (rule 10, `data["step"]`), written before the side effect, and every step checks the disk first, so a
  crash at any point resumes where it stopped and never merges twice:

    * `new` -> `check` (`fx.check/1`: the old validations; records the branch tip) -> `accepted`, step `checked`;
    * `accepted` -> waits while another land of the same repo is live (OneLive), the oldest waiting one goes
      first -> `running`, step `merging`;
    * `merging`: `fx.merged?/1` (the branch's work already in main, rebase included) or `fx.merge/1` -> step
      `merged` with the sha;
    * `merged`: `fx.removed?/1` or `fx.remove/1` -> `done` with the result (a failed cleanup is still a land).

  OneLive holds per repo: within a topic by the step machine, across topics (each topic has its own store) by the
  repo's land lock that `merge_core/6` takes.

  Any step error ends the request `failed` with the reason (LandsRecorded). When a land goes final the next
  waiting land of the repo is woken, and the manager gets a `wake` request (D2) when the land names one.

  Does nothing while the `land` switch for the topic is not `"new"`. Effects come from `state.fx` (default
  `Polianka.Records.Requests.Land.World`), so tests run the machine against a fake world.
  """

  use Polianka.Records.Reconciler

  alias Polianka.Records.{Reconciler, Record, Requests, Store}

  @kind "land"
  @live ~w(merging merged)

  def kind, do: @kind

  @doc "Submit a land as `writer`. `data`: name, repo, branch, path, main, tests, check, session, manager."
  def submit(store, writer, topic, id, data, opts \\ []),
    do:
      Requests.submit(
        store,
        writer,
        @kind,
        id,
        Keyword.merge([topic: topic, data: Map.put(data, "topic", topic)], opts)
      )

  @impl true
  def fetch(_key, _state), do: {:ok, :deferred}

  @impl true
  def reconcile(%Record{} = r, _actual, state) do
    if Requests.acting?(state, @kind, r.topic),
      do: step(r, Requests.fx(state, __MODULE__.World), state),
      else: :unchanged
  end

  defp step(%Record{state: "new", data: d}, fx, _state) do
    case fx.check(d) do
      {:ok, extra} ->
        {:advance, "accepted", "checked",
         Map.merge(extra, %{"step" => "checked", "queued_ms" => System.os_time(:millisecond)})}

      {:error, why} ->
        {:error, "check failed: " <> to_string(why)}
    end
  end

  defp step(%Record{state: "accepted"} = r, _fx, state) do
    case blocker(Requests.store_of(state), r) do
      nil -> {:advance, "running", "merging", %{"step" => "merging"}}
      # woken by the blocker's final write (`wake_next/3`) or the sweep
      _other -> :unchanged
    end
  end

  defp step(%Record{state: "running", data: %{"step" => "merging"} = d}, fx, _state) do
    if fx.merged?(d) do
      {:advance, "running", "merged (found in main)", %{"step" => "merged", "sha" => d["sha"] || d["tip"]}}
    else
      case fx.merge(d) do
        {:ok, extra} -> {:advance, "running", "merged", Map.merge(extra, %{"step" => "merged"})}
        {:error, why} -> {:error, "merge failed: " <> to_string(why)}
      end
    end
  end

  defp step(%Record{state: "running", data: %{"step" => "merged"} = d}, fx, _state) do
    rm = if fx.removed?(d), do: %{"removed" => true}, else: remove(fx, d)
    base = Map.take(d, ~w(commits files lines checked))
    result = Map.merge(base, Map.merge(%{"sha" => d["sha"], "main" => d["main"], "name" => d["name"]}, rm))
    {:advance, "done", "landed", %{"step" => "removed", "result" => result}}
  end

  defp step(%Record{state: "running", data: d}, _fx, _state),
    do: {:error, "unknown land step #{inspect(d["step"])}"}

  defp remove(fx, d) do
    case fx.remove(d) do
      :ok -> %{"removed" => true}
      {:error, why} -> %{"removed" => false, "delete_error" => to_string(why)}
    end
  end

  @doc """
  The land that keeps `r` waiting, or nil: a live land of the same repo, else an older waiting one (by
  `queued_ms`, then id), so concurrent passes agree on who goes first.
  """
  def blocker(store, %Record{} = r) do
    others =
      store
      |> Requests.open(kinds: [@kind], owner: r.owner)
      |> Enum.filter(&(&1.id != r.id and &1.data["repo"] == r.data["repo"]))

    live = Enum.find(others, &(&1.state == "running" and &1.data["step"] in @live))

    cond do
      live -> live.id
      older = Enum.find(others, &(&1.state == "accepted" and order(&1) < order(r))) -> older.id
      true -> nil
    end
  end

  defp order(r), do: {r.data["queued_ms"] || 0, r.id}

  @impl true
  def finish(item, result, ctx) do
    res = Reconciler.write_result(item, result, ctx)

    with {:ok, %Record{} = r} <- res, true <- Record.final?(r) do
      wake_next(ctx.store, ctx.writer, r)
      wake_manager(ctx.store, ctx.writer, r)
    end

    res
  end

  # The next waiting land of the repo moves to running here, so it does not wait for a sweep.
  defp wake_next(store, writer, r) do
    next =
      store
      |> Requests.open(kinds: [@kind], owner: r.owner, states: ["accepted"])
      |> Enum.filter(&(&1.data["repo"] == r.data["repo"]))
      |> Enum.min_by(&order/1, fn -> nil end)

    if next && blocker(store, next) == nil,
      do: Store.advance(store, writer, @kind, next.id, "running", %{reason: "merging", data: %{"step" => "merging"}})
  end

  # Spec issue 5: the manager wakes on the result record, failure included (answers Q4: a D2 `wake` request).
  defp wake_manager(store, writer, %Record{data: %{"manager" => m}} = r) when is_binary(m) and m != "" do
    line = "land #{r.data["name"] || r.id}: #{r.state}#{if r.reason, do: " (#{r.reason})", else: ""}"

    Store.request(store, writer, "wake", "land:" <> r.id,
      topic: r.topic,
      owner: writer,
      data: %{"ask" => "land:" <> r.id, "session" => m, "line" => line, "attempts" => 0}
    )
  end

  defp wake_manager(_store, _writer, _r), do: :ok
end

defmodule Polianka.Records.Requests.Land.World do
  @moduledoc """
  Real-world effects of a land: git reads for the disk checks, `Polianka.Tools.Worktree.Land.merge_core/6` for
  the merge itself (below the records gate, so it never re-enters it; under its land lock), and
  `Lifecycle.remove/6` for cleanup. `data["ctx"]` carries the tool context fields the old path needs.
  """

  alias Polianka.Worktrees.Git

  # tool context fields the old land path reads; anything else in data["ctx"] is ignored
  @ctx_keys %{
    "topic" => :topic,
    "session_id" => :session_id,
    "manager" => :manager,
    "node" => :node,
    "cwd" => :cwd,
    "role" => :role,
    "wt_root" => :wt_root,
    "project_roots" => :project_roots,
    "root_sid" => :root_sid
  }

  def check(d) do
    with repo when is_binary(repo) <- d["repo"] || {:error, "no repo"},
         branch when is_binary(branch) <- d["branch"] || {:error, "no branch"},
         {:ok, tip} <- Git.run(repo, ["rev-parse", branch]) do
      {:ok, %{"tip" => String.trim(tip)}}
    else
      {:error, why} -> {:error, inspect(why)}
    end
  end

  @doc """
  True when the branch's work is in main now. The old land rebases before it moves main, so the check-time tip is
  not what lands: the branch's current tip is an ancestor of main, or `git cherry` finds every branch commit's
  patch in main.
  """
  def merged?(%{"repo" => repo, "branch" => branch, "main" => main}) when is_binary(branch) and is_binary(main) do
    ancestor?(repo, branch, main) or cherry_empty?(repo, main, branch)
  end

  def merged?(_d), do: false

  defp ancestor?(repo, a, b), do: match?({:ok, _}, Git.run(repo, ["merge-base", "--is-ancestor", a, b]))

  defp cherry_empty?(repo, main, branch) do
    case Git.run(repo, ["cherry", main, branch]) do
      {:ok, out} -> not Enum.any?(String.split(out, "\n"), &String.starts_with?(&1, "+"))
      _ -> false
    end
  end

  def merge(d) do
    ctx = Map.merge(%{topic: d["topic"], session_id: d["session"]}, ctx_of(d["ctx"] || %{}))

    try do
      r =
        Polianka.Tools.Worktree.Land.merge_core(ctx, d["name"], d["tests"], d["check"], d["node"],
          remove: false,
          only: d["only"]
        )

      {:ok,
       %{
         "sha" => r.sha,
         "main" => r.main,
         "commits" => r.commits,
         "files" => r.files,
         "lines" => r.lines,
         "checked" => r.checked
       }}
    rescue
      e -> {:error, Exception.message(e)}
    catch
      kind, why -> {:error, "#{kind}: #{inspect(why)}"}
    end
  end

  defp ctx_of(m), do: for({k, v} <- m, a = @ctx_keys[k], into: %{}, do: {a, v})

  @doc "True only when the tree's path is known and gone from disk."
  def removed?(%{"path" => p}) when is_binary(p) and p != "", do: not File.dir?(p)
  def removed?(_d), do: false

  def remove(d) do
    ctx = Map.merge(%{topic: d["topic"], session_id: d["session"]}, ctx_of(d["ctx"] || %{}))

    case Polianka.Tools.Worktree.Lifecycle.remove(ctx, d["name"], false, d["node"], "landed", d["only"]) do
      %{removed: true} -> :ok
      %{delete_error: why} -> {:error, to_string(why)}
      %{dirty: true} -> {:error, "worktree has uncommitted files"}
    end
  rescue
    e -> {:error, Exception.message(e)}
  catch
    kind, why -> {:error, "#{kind}: #{inspect(why)}"}
  end
end
