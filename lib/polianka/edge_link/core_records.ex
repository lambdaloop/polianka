defmodule Polianka.EdgeLink.CoreRecords do
  @moduledoc """
  Records path of `Polianka.EdgeLink.Core` commands (spec c13), split out of Core: each command is also an
  `adhoc` request with the same id and its result is recorded on it (`Polianka.Records.Requests.Fill`); a failed
  record write is logged and the log alone carries on. Pure functions called from the Core process.
  """
  require Logger
  alias Polianka.EdgeLink.CmdLog
  alias Polianka.Records.Requests
  alias Polianka.Records.Requests.Fill

  @doc "A command just logged: also its `adhoc` request."
  def created(store, edge, c), do: records(edge, :ok, fn -> submit_record(store, edge, c) end)

  # records path: the command as an `adhoc` request, same id; a failure leaves the log as the only copy
  def submit_record(store, edge, c) do
    case Requests.submit(store, "hub", Fill.kind(), c["id"], Fill.fields(edge, c)) do
      {:ok, _} = ok ->
        ok

      {:error, why} = e ->
        Logger.warning("cmd #{c["id"]} edge #{edge}: adhoc record not written (#{inspect(why)}), log only")
        e
    end
  end

  # records path: the edge answer on the request (a command logged before the switch gets its request first);
  # a repeat of a final answer is `{:ok, :duplicate}` (issue 3), any error is logged and the old path goes on
  def record_result(store, %{"edge" => edge} = c, p) when is_binary(edge),
    do: records(edge, :old, fn -> record_result_new(store, edge, c, p) end)

  def record_result(_, _, _), do: :old

  # a repeat of a final answer is not announced again
  def announce?(store, c, p), do: record_result(store, c, p) != {:ok, :duplicate}

  defp record_result_new(store, edge, %{"id" => id} = c, p) do
    case Fill.result(store, edge, id, p["status"], p["result"]) do
      {:ok, _} = ok ->
        ok

      {:error, _} ->
        with({:ok, _} <- submit_record(store, edge, c), do: Fill.result(store, edge, id, p["status"], p["result"]))
    end
    |> tap(fn
      {:ok, _} -> :ok
      e -> Logger.warning("cmd #{id} edge #{edge}: adhoc result not recorded (#{inspect(e)}), log only")
    end)
  end

  # records reads raise on a store error (`Polianka.Records.Store`): log it, the command log goes on alone
  def records(edge, fallback, fun) do
    fun.()
  rescue
    e in RuntimeError ->
      Logger.warning("edge #{edge}: adhoc records failed (#{Exception.message(e)}), command log only")
      if is_function(fallback, 0), do: fallback.(), else: fallback
  end

  # fill the records from the log once, then the log with final records applied
  def load_cmds(store, edge),
    do: records(edge, fn -> CmdLog.load(store, edge) end, fn -> fill_and_load(store, edge) end)

  defp fill_and_load(store, edge) do
    case Fill.fill(store, store, edge) do
      {:ok, %{errors: []}} -> :ok
      r -> Logger.warning("edge #{edge}: adhoc fill incomplete (#{inspect(r)}), those commands stay log only")
    end

    Fill.old_queue(store, store, edge)
  end
end
