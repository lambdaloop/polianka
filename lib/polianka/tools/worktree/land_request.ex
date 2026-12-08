defmodule Polianka.Tools.Worktree.LandRequest do
  @moduledoc """
  The records path of `hub_worktree land` / `hub_git land` (shared-edits entry E, rule 7: request before action).

  When this node runs the topic's land runner (the topic node, whose store is `Polianka.Topic.Stores.via/1`), the
  tool writes a `land` request (`Polianka.Records.Requests.Land`) and waits for it; the runner does the merge and
  the removal. Anywhere else (the hub) it returns `:old` and the caller lands in the tool. A request that cannot be
  written is logged and lands in the tool too, so a records fault never blocks a land.

  The tool's validations (ownership, commit gate, caller check) run before this, in the tool. Called outside any
  shared GenServer: it runs in the tool's budget worker.
  """

  require Logger

  alias Polianka.Records.Requests
  alias Polianka.Records.Requests.Land, as: LandRec
  alias Polianka.Tools.Worktree.{Trees, Util}

  @kind "land"
  # a land waits for the lock and runs the check; the old path blocked the tool as long
  @wait_ms 3 * 60 * 60 * 1000
  # tool context fields the runner needs (plain data; functions and pids stay here)
  @ctx_keys ~w(cwd role wt_root project_roots root_sid)a

  @doc """
  `:old`, `{:ok, result}` (the old land's result map plus `:request`) or `{:pending, reply}` when the request is not
  final after the wait. A failed or cancelled request raises the tool error `land_failed`.
  """
  def land(ctx, name, tests, check, node, only) do
    case store_for(ctx.topic) do
      nil -> :old
      store -> submit(ctx, store, Trees.must(ctx, name, only), %{tests: tests, check: check, node: node, only: only})
    end
  end

  defp submit(ctx, store, w, a) do
    repo = Trees.repo_of(ctx, w)
    id = "#{w["name"]}-#{System.os_time(:millisecond)}-#{System.unique_integer([:positive])}"

    data = %{
      "name" => w["name"],
      "repo" => repo,
      "branch" => w["branch"],
      "path" => w["path"],
      "main" => Trees.main_branch(repo),
      "tests" => a.tests,
      "check" => a.check,
      "session" => ctx.session_id,
      "node" => a.node || w["owner"],
      "only" => a.only,
      "ctx" => for(k <- @ctx_keys, v = ctx[k], v != nil, into: %{}, do: {to_string(k), v})
    }

    case safe(fn -> LandRec.submit(store, "session:" <> ctx.session_id, ctx.topic, id, data) end) do
      {:ok, {:ok, _rec}} ->
        Logger.info("land #{w["name"]}: request land:#{id} written, waiting")
        answer(ctx, store, w, id, Requests.wait(store, @kind, id, @wait_ms))

      other ->
        Logger.warning("land #{w["name"]}: records write failed (#{inspect(other)}), landing on the old path")
        :old
    end
  end

  defp answer(ctx, _store, w, id, %{state: "done"} = r) do
    res = r.data["result"] || %{}
    Logger.info("land #{w["name"]}: request land:#{id} done at #{res["sha"]}")

    if res["removed"],
      do: Trees.emit(ctx, r.data["node"], Trees.payload(w, "removed"), "worktree #{w["name"]} removed (landed)")

    {:ok,
     %{
       sha: res["sha"],
       main: res["main"] || r.data["main"],
       files: res["files"] || 0,
       lines: res["lines"] || 0,
       commits: res["commits"] || 0,
       checked: res["checked"] == true,
       removed: res["removed"] == true,
       delete_error: res["delete_error"],
       request: id
     }}
  end

  defp answer(_ctx, _store, w, id, %{state: st} = r) when st in ["failed", "cancelled"] do
    Logger.warning("land #{w["name"]}: request land:#{id} #{st}: #{r.reason}")
    Util.fail("land_failed", "land #{w["name"]} #{st}: #{r.reason} (request land:#{id})")
  end

  # the tool stops waiting: the end still reaches the session as a wake (recs.qnt landed/landfail)
  defp answer(ctx, store, w, id, r) do
    Logger.warning("land #{w["name"]}: request land:#{id} not final after the wait, waking the session at its end")
    wake = Requests.wake_when_final(store, "session:" <> ctx.session_id, {@kind, id}, ctx.topic, ctx.session_id)

    if match?({:error, _}, wake),
      do: Logger.warning("land #{w["name"]}: wake for land:#{id} not written: #{inspect(wake)}")

    {:pending, Requests.reply(r) || %{id: id, kind: @kind, state: "missing"}}
  end

  @doc "The topic's records store when this node runs its land runner, else nil."
  def store_for(topic) do
    case Polianka.Config.get(:test_land_records_store) do
      f when is_function(f, 1) -> f.(topic)
      _ -> node_store(topic)
    end
  end

  defp node_store(topic) do
    if is_binary(topic) and Polianka.TopicNode.Boot.config()[:id] == topic and
         Registry.lookup(Polianka.Topic.StoreRegistry, topic) != [],
       do: Polianka.Topic.Stores.via(topic)
  rescue
    # no store registry on this node: not a topic node
    ArgumentError -> nil
  end

  defp safe(f) do
    {:ok, f.()}
  rescue
    e -> {:error, Exception.message(e)}
  catch
    :exit, why -> {:error, "exit: #{inspect(why)}"}
  end
end
