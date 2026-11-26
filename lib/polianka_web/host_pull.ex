defmodule PoliankaWeb.HostPull do
  @moduledoc """
  Hub pages that pull from the workstation on demand (TS web/toolfull.fetch_full, subagents.pull): a human web
  command to the node's topic, awaited. `transcript_pull` answers are stored by `Topic.Server` (put_pull_result);
  `subagent_pull` pages are shown, not stored. App env `:host_pull_cmd` (a 4-arity fun) replaces the round trip in tests.
  """
  alias Polianka.Topic
  alias PoliankaWeb.Read

  @doc "Run `op` on node `nid`: `{:ok, data}` or `{:error, why}` (a short human reason)."
  def run(nid, op, args, t \\ 20_000) do
    case Polianka.Config.get(:host_pull_cmd) do
      f when is_function(f, 4) -> f.(nid, op, args, t)
      _ -> run_cmd(nid, op, args, t)
    end
  end

  defp run_cmd(nid, op, args, t) do
    with {:ok, tid} <- ok(Read.topic_of(nid, 2_000)),
         {:ok, _} <- ok(Read.ensure_topic(tid, 2_000)),
         {:ok, %{"id" => id}} <-
           ok(
             safe(fn ->
               Topic.command(
                 tid,
                 %{"op" => op, "args" => Map.put(args, "node", nid), "node" => nid, "actor" => "human", "via" => "web"},
                 2_000
               )
             end)
           ) do
      case safe(fn -> Polianka.Commands.await(tid, id, t) end) do
        {:ok, %{"status" => s} = c} when s in ["ok", "applied"] ->
          {:ok, c["data"] || c["result"] || %{}}

        {:ok, %{"status" => s} = c} when s in ["failed", "dead", "expired"] ->
          {:error, to_string(c["detail"] || c["error"] || "failed")}

        {:ok, _} ->
          {:error, "the workstation didn't answer"}

        e ->
          ok(e)
      end
    end
  end

  defp ok({:ok, _} = r), do: r
  defp ok({:error, :not_found}), do: {:error, "unknown session"}
  defp ok({:error, e}) when is_binary(e), do: {:error, e}
  defp ok({:error, e}), do: {:error, inspect(e)}
  defp ok(e), do: {:error, inspect(e)}

  defp safe(f) do
    f.()
  catch
    :exit, _ -> {:error, "topic offline"}
  end
end
