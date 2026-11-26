defmodule Polianka.Commands.Native do
  @moduledoc "The default sender of a native topic's commands: enqueue on EdgeLink.Core and wait for its command.result."

  # Default native sender: enqueue on EdgeLink.Core and poll until applied/failed/expired (30 s).
  def command(edge, id, frame, timeout \\ 30_000) do
    core = Polianka.Config.get(:edge_core) || Polianka.EdgeLink.Core

    case core.command(edge, "topic:" <> id, frame, timeout) do
      # a resume answers with its first start (the edge waits up to 30 s for it)
      {:ok, _} ->
        wait = if frame["op"] == "resume", do: max(timeout, 45_000), else: timeout
        idem_key = "topic:" <> id
        pubsub? = Process.whereis(Polianka.PubSub) != nil
        if pubsub?, do: Phoenix.PubSub.subscribe(Polianka.PubSub, "cmd:" <> idem_key)

        try do
          poll(core, idem_key, System.monotonic_time(:millisecond) + wait)
        after
          if pubsub?, do: Phoenix.PubSub.unsubscribe(Polianka.PubSub, "cmd:" <> idem_key)
        end

      other -> {:error, other}
    end
  end

  # woken by the `command_result` broadcast of the core; the 200 ms re-read covers a core that does not broadcast
  defp poll(core, idem_key, deadline) do
    case core.command_status(idem_key) do
      %{"status" => "applied", "result" => r} ->
        {:ok, r}

      %{"status" => s} = r when s in ["failed", "expired"] ->
        {:error, (is_map(r["result"]) && r["result"]["error"]) || s}

      # the edge crashed after it started the command: it never re-applies it, so waiting is pointless (G3)
      %{"status" => "unknown"} ->
        {:error, "unknown: the edge restarted while it applied the command"}

      _ ->
        if System.monotonic_time(:millisecond) > deadline do
          {:error, "timeout"}
        else
          receive do
            {:command_result, ^idem_key, _} -> :ok
          after
            200 -> :ok
          end

          poll(core, idem_key, deadline)
        end
    end
  end
end
