defmodule Polianka.Edge.Commands.Access do
  @moduledoc "Pure part of the `grant` and `auto_add` family (step 10)."

  @doc "Plan of a grant command: `{:create, attrs}`, `{:revoke, id}` or `{:error, msg}`."
  @spec grant_plan(map, String.t() | nil) :: {:create, map} | {:revoke, String.t()} | {:error, String.t()}
  def grant_plan(c, sid) do
    a = c["args"] || c

    case a["op"] do
      "create" -> create_plan(c, a, sid)
      "revoke" -> revoke_plan(a)
      op -> {:error, "grant: unknown op #{inspect(op)}"}
    end
  end

  defp create_plan(c, a, sid) do
    cls = a["d12_class"] || a["class"]

    if is_binary(cls) and is_map(a["scope"] || %{}) do
      {:create,
       reject_nil(%{"class" => cls, "scope" => a["scope"] || %{}, "topic" => c["topic"], "session" => a["session"] || sid,
         "by" => if(c["actor"] in [nil, "human"], do: "human", else: c["actor"]), "via" => a["via"] || "web", "when" => a["when"],
         "expires_at" => a["expires_at"], "allows" => a["allows"] || a["note"], "note" => a["note"]})}
    else
      {:error, "grant: d12_class required"}
    end
  end

  defp revoke_plan(a) do
    gid = a["policy"] || a["grant"]
    if is_binary(gid), do: {:revoke, gid}, else: {:error, "grant: policy id required"}
  end

  @doc "Access after auto_add: the current write list plus `entry`, with a note on the path."
  @spec auto_add_next(map, String.t(), String.t()) :: map
  def auto_add_next(cur, entry, note) do
    next = Polianka.Core.ToolHandler.Tools.merge_access(cur, %{"write" => [entry]})
    Map.update(next, "write_notes", %{entry => note}, &Map.put(&1 || %{}, entry, note))
  end

  @doc "What auto_add tells the agent."
  @spec auto_add_text(String.t(), String.t(), boolean) :: String.t()
  def auto_add_text(entry, note, restart?) do
    "Added #{entry} to your writes (#{note})#{if restart?, do: "; it becomes writable when your session restarts at your next tool call", else: ""}."
  end

  defp reject_nil(m), do: Map.reject(m, fn {_, v} -> is_nil(v) end)
end
