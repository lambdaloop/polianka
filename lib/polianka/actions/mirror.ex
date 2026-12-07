defmodule Polianka.Actions.Mirror do
  @moduledoc """
  The actions server's side of the `action` records switch (`Polianka.Records.Switch`, kind `"action"`, per topic).

    * `"old"` (also: no `:records_store` dep): nothing is written; the server's own state is the verdict.
    * `"shadow"`: every run is mirrored as an `action` request (`Polianka.Records.Requests.Action`): `running` with
      the run host's identity at start, its end state with the verdict line at the end. The reconciler does not act
      in shadow; the server's verdict is compared with the record's (`Polianka.Records.Shadow`).
    * `"new"`: mirrored the same way, and the reconciler owns the record's liveness: a run whose host is gone ends
      `failed` "child gone (...)" from the records side too, even when this server never starts again.

  The record id is the run id and the store keeps one end state, so the server's verdict and the reconciler's can
  not both land: the first one wins, the second write is a no-op. Mirror errors are logged and never reach the run.
  """

  require Logger

  alias Polianka.Records.{Requests, Shadow, Switch}
  alias Polianka.Records.Requests.Action

  @kind "action"

  @doc "Switch mode for the server's topic (`\"old\"` without a store)."
  def mode(st) do
    case store(st) do
      nil -> "old"
      s -> Switch.mode(s, @kind, st.topic)
    end
  end

  @doc "Mirror a started run as a running `action` request."
  def started(st, run) do
    guard(st, run, fn s ->
      host = run["host"] || %{}

      data = %{
        "name" => run["name"],
        "args" => run["args"],
        "os_pid" => host["os_pid"],
        "boot_id" => host["boot_id"],
        "start_ticks" => host["start_ticks"],
        "started_ms" => System.system_time(:millisecond),
        "last_output_ms" => System.system_time(:millisecond),
        "log" => run["log"],
        # the actions server runs it: the reconciler must never start it a second time
        "host" => "server"
      }

      owner = Action.owner(st.topic, run["name"])

      with {:ok, _} <- Action.submit(s, owner, st.topic, run["id"], data, owner: owner) do
        Polianka.Records.Store.advance(s, owner, @kind, run["id"], "running", %{reason: "started by the actions server"})
      end
    end)
  end

  @doc "Mirror the end of a run (its one verdict); in shadow, first check the record tracked the run as open."
  def ended(st, run) do
    # a run of an `adhoc` request record writes that request's result too
    Polianka.Actions.Adhoc.ended(st, run)

    guard(st, run, fn s ->
      owner = Action.owner(st.topic, run["name"])
      state = verdict(run)

      # shadow: before the verdict lands, the record must have tracked this run as open (a missing or already
      # closed record is a mirror gap: the records path would not have known the run, or would have ended it
      # differently). Compared before the write, else the record would only echo the server's verdict.
      if mode(st) == "shadow" do
        before = Requests.get(s, @kind, run["id"])
        open? = before != nil and before.state in ~w(new accepted running)
        Shadow.run(@kind, st.topic, %{"tracked_open" => true}, fn -> %{"tracked_open" => open?} end)
      end

      Requests.result(s, owner, {@kind, run["id"]}, state, %{"outcome" => run["outcome"]}, run["line"] || state)
    end)
  end

  @doc "The request end state for a run's verdict."
  def verdict(%{"outcome" => o}) when o in ["ok", "done", "succeeded"], do: "done"
  def verdict(%{"outcome" => "cancelled"}), do: "cancelled"
  def verdict(_run), do: "failed"

  defp guard(st, run, fun) do
    case store(st) do
      nil ->
        :ok

      s ->
        if mode(st) in ~w(shadow new), do: fun.(s), else: :ok
    end
  rescue
    e -> Logger.warning("actions mirror #{run["id"]}: #{Exception.message(e)}")
  catch
    k, cause -> Logger.warning("actions mirror #{run["id"]}: #{k} #{inspect(cause)}")
  end

  defp store(%{deps: deps}) when is_map(deps), do: deps[:records_store]
  defp store(%{deps: deps}) when is_list(deps), do: deps[:records_store]
  defp store(_), do: nil
end
