defmodule Polianka.Commands.Native do
  @moduledoc "The default sender of a native topic's commands: enqueue on EdgeLink.Core and wait for its command.result."

  alias Polianka.Commands.Edge, as: EdgeQueue

  # Default native sender: enqueue on EdgeLink.Core and wait until applied/failed/expired (30 s).
  def command(edge, id, frame, timeout \\ 30_000) do
    core = Polianka.EdgeLink.Hub.core(edge)

    case EdgeQueue.enqueue(edge, "topic:" <> id, frame, timeout, core) do
      # a resume answers with its first start (the edge waits up to 30 s for it)
      {:ok, _} ->
        wait = if frame["op"] == "resume", do: max(timeout, 45_000), else: timeout
        await(core, "topic:" <> id, wait)

      other ->
        {:error, other}
    end
  end

  # the core's answer for the command it queued (see Commands.Edge.await/3: woken by its broadcast, re-read as a fallback)
  defp await(core, idem_key, wait) do
    case EdgeQueue.await(idem_key, wait, core) do
      {:ok, %{"status" => "applied", "result" => r}} ->
        {:ok, r}

      {:ok, %{"status" => s} = r} when s in ["failed", "expired"] ->
        {:error, (is_map(r["result"]) && r["result"]["error"]) || s}

      # the edge crashed after it started the command: it never re-applies it, so waiting is pointless (G3)
      {:ok, %{"status" => "unknown"}} ->
        {:error, "unknown: the edge restarted while it applied the command"}

      {:error, :timeout} ->
        {:error, "timeout"}
    end
  end
end
