defmodule Polianka.Records.Requests.SessionRun do
  @moduledoc """
  Owner reconciler for the `session_run` wanted kind: whether a session should run. Id is the session id; the
  wanted half (deciders lili, manager, session, hub) carries `data["run"]` = `running` | `paused` | `stopped`
  (complete, kill, resume, pause, reopen, release, archive map onto it). The owner (`node:<topic>`) makes the world
  match through lane A's `Polianka.Machine.Daemon` (`start_session/2`, `stop_session/3`) and writes the seen half
  `ok` with `data["run"]` read back from `status/1` after the act (an act that left the session as it was is an
  error, retried).

  While the switch for `session_run` on the topic is not `new`, the reconciler neither acts nor writes seen (the
  old lifecycle path owns the session), so a stale seen can never claim work it did not do.

  Effects (`state.fx`, default `World`): `status/1` (-> "running" | "paused" | "stopped"), `start/2`, `stop/2`.
  """

  use Polianka.Records.Reconciler

  alias Polianka.Records.{Reconciler, Record, Requests, Store}

  @kind "session_run"
  @runs ~w(running paused stopped)

  def kind, do: @kind

  @doc "Write what `writer` wants for session `sid`: `run` in #{inspect(@runs)}; `extra` merges into data."
  def want(store, writer, topic, sid, run, extra \\ %{}) when run in @runs do
    data = Map.merge(%{"run" => run, "session" => sid}, Map.new(extra, fn {k, v} -> {to_string(k), v} end))
    Store.want(store, writer, @kind, sid, %{topic: topic, owner: Requests.owner(topic), data: data})
  end

  @impl true
  def fetch(_key, _state), do: {:ok, :deferred}

  @impl true
  def reconcile(%{wanted: %Record{} = w}, _actual, state) do
    if Requests.acting?(state, @kind, w.topic), do: act(w, Requests.fx(state, __MODULE__.World)), else: :skip
  end

  def reconcile(_pair, _actual, _state), do: :skip

  # the topic or the session ended (rule 8): stop it and say the record is gone
  defp act(%Record{} = w, fx) when w.state == "ending" do
    case fx.status(w.id) do
      s when s in ["stopped", "unknown"] -> {:seen, "gone", "ended", %{"run" => "stopped"}}
      _ -> stop_gone(w, fx)
    end
  end

  defp act(%Record{data: d} = w, fx) do
    want = d["run"] || "running"
    now = fx.status(w.id)

    cond do
      now == want ->
        {:ok, "already " <> want, %{"run" => now}}

      want == "running" ->
        fx.start(w.id, d) |> observed(w, fx, want, "started", "start failed: ")

      true ->
        fx.stop(w.id, want) |> observed(w, fx, want, want, "stop failed: ")
    end
  end

  # the seen half says what the session is after the act, read back, never what was wanted: an act that returned
  # ok but left the session as it was is an error (retried), not a claim
  defp observed({:error, why}, _w, _fx, _want, _ok, failed), do: {:error, failed <> to_string(why)}

  defp observed(_ok, w, fx, want, ok, failed) do
    case fx.status(w.id) do
      ^want -> {:ok, ok, %{"run" => want}}
      "unknown" when want == "stopped" -> {:ok, ok, %{"run" => "stopped"}}
      now -> {:error, failed <> "session is " <> to_string(now) <> " after the act"}
    end
  end

  defp stop_gone(w, fx) do
    case fx.stop(w.id, "ended") do
      {:error, why} -> {:error, "stop failed: " <> to_string(why)}
      _ -> {:seen, "gone", "ended", %{"run" => "stopped"}}
    end
  end

  @impl true
  def finish(_pair, :skip, _ctx), do: {:ok, :unchanged}
  def finish(pair, result, ctx), do: Reconciler.write_result(pair, result, ctx)
end

defmodule Polianka.Records.Requests.SessionRun.World do
  @moduledoc """
  Real effects of `session_run`: the runtime row status read, and the old lifecycle commands (`resume`, `pause`,
  `complete_session`) applied through lane A's daemon guards (`Polianka.Records.Requests.Edge`).
  """

  alias Polianka.Records.Requests.Edge

  def status(sid) do
    case Edge.status(sid) do
      nil -> "unknown"
      s when s in ~w(starting live) -> "running"
      "paused" -> "paused"
      _ -> "stopped"
    end
  end

  def start(sid, d) do
    cmd = %{"op" => "resume", "session" => sid, "topic" => d["topic"], "wait" => false}
    Edge.start(sid, fn -> Edge.apply_cmd(cmd) end, fn -> Edge.start_allowed?(d["topic"]) end)
  end

  def stop(sid, why) do
    op = if why == "paused", do: "pause", else: "complete_session"
    Edge.stop(sid, why, fn -> Edge.apply_cmd(%{"op" => op, "session" => sid}) end)
  end
end
