defmodule Polianka.Commands.Native do
  @moduledoc "The default sender of a native topic's commands: enqueue on EdgeLink.Core and poll for the outcome."

  # Default native sender: enqueue on EdgeLink.Core and poll until applied/failed/expired (30 s).
  def command(edge, id, frame, timeout \\ 30_000) do
    core = Polianka.Config.get(:edge_core) || Polianka.EdgeLink.Core

    case core.command(edge, "topic:" <> id, frame, timeout) do
      # a resume answers with its first start (the edge waits up to 30 s for it)
      {:ok, _} ->
        wait = if frame["op"] == "resume", do: max(timeout, 45_000), else: timeout
        poll(core, "topic:" <> id, System.monotonic_time(:millisecond) + wait, 5)

      other -> {:error, other}
    end
  end

  # backoff 5, 10, 20 ... 100 ms: a command the edge applies in a few ms is reported in a few ms
  defp poll(core, idem, deadline, wait) do
    case core.command_status(idem) do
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
          Process.sleep(wait)
          poll(core, idem, deadline, min(wait * 2, 100))
        end
    end
  end
end
