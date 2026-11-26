defmodule PoliankaWeb.Actions.PagesA do
  @moduledoc """
  Commands for the hub pages lane A: revert a root-made commit (bs9_build.py `/api/commits/{sha}/revert`),
  audit-row undo (routes.py `/api/audit/{rowid}/undo`), sandbox_ctl on/off/reprobe (routes.py
  `/api/{nodes,topics}/.../sandbox`). Each sends a human web command through `Polianka.Topic.command/3`,
  like `PoliankaWeb.Actions`. Reads go through `PoliankaWeb.HomeLive.Pages.read/2` so tests can fake them.
  """
  alias PoliankaWeb.HomeLive.Pages

  @sha ~r/\A[0-9a-fA-F]{7,64}\z/

  @doc "revert_commit{sha} to the topic root (H, core §7.5)."
  def revert_commit(tid, sha, opts \\ []) do
    if is_binary(sha) and Regex.match?(@sha, sha),
      do: root_cmd(tid, "revert_commit", %{"sha" => sha}, opts),
      else: {:error, {:bad_arg, "sha must be a hex commit id"}}
  end

  @doc """
  Undo an audit row: its stored `undo {op, args}` goes to `args.node` (else the row's node, else the root).
  Hub-only undos (`hub_action`) have no host op here: `{:error, :not_supported}`.
  """
  def audit_undo(tid, rowid, opts \\ []) do
    with {:ok, rows} <- Pages.read(:table, [tid, "audit_rows"]) do
      case Enum.find(rows, &(to_string(PoliankaWeb.Components.Data.g(&1, :event_rowid)) == to_string(rowid))) do
        nil ->
          {:error, :not_found}

        r ->
          undo = dec(PoliankaWeb.Components.Data.g(r, :undo))

          cond do
            PoliankaWeb.Components.Data.g(r, :undone_by) ->
              {:error, :already_undone}

            not is_map(undo) or not is_binary(undo["op"]) ->
              {:error, :not_supported}

            true ->
              args = if is_map(undo["args"]), do: undo["args"], else: %{}
              node = if is_binary(args["node"]), do: args["node"], else: PoliankaWeb.Components.Data.g(r, :node)
              # R13: the undo runs with the audited row's actor, never upgraded to human
              opts =
                Keyword.put(opts, :actor, PoliankaWeb.Actions.replay_actor(PoliankaWeb.Components.Data.g(r, :actor)))

              if is_binary(node),
                do: cmd(tid, node, undo["op"], args, opts),
                else: root_cmd(tid, undo["op"], args, opts)
          end
      end
    end
  end

  @doc "sandbox_ctl {node, op} (core §17.7): `nid` nil = topic-wide via the root."
  def sandbox_ctl(tid, nid, op, opts \\ [])

  def sandbox_ctl(tid, nid, op, opts) when op in ~w(on off reprobe) do
    if is_binary(nid) and nid != "",
      do: cmd(tid, nid, "sandbox_ctl", %{"node" => nid, "op" => op}, opts),
      else: root_cmd(tid, "sandbox_ctl", %{"node" => nil, "op" => op}, opts)
  end

  def sandbox_ctl(_, _, _, _), do: {:error, {:bad_arg, "op must be on|off|reprobe"}}

  # ------------------------------------------------------------------ plumbing (mirrors PoliankaWeb.Actions)

  defp root_cmd(tid, op, args, opts) do
    with {:ok, ts} <- Pages.read(:table, [tid, "topics"]) do
      case Enum.find(List.wrap(ts), &(PoliankaWeb.Components.Data.g(&1, :id) == tid)) do
        nil ->
          {:error, :not_found}

        t ->
          case PoliankaWeb.Components.Data.g(t, :root_session) do
            r when is_binary(r) -> cmd(tid, r, op, args, opts)
            _ -> {:error, :not_found}
          end
      end
    end
  end

  defp cmd(tid, node, op, args, opts) do
    c = %{
      "op" => op,
      "args" => args,
      "node" => node,
      "actor" => opts[:actor] || "human",
      "via" => "web",
      "idem_key" => opts[:idem_key]
    }

    sender = Polianka.Config.get(:test_pages_a_command) || (&default_send/2)
    sender.(tid, c)
  end

  defp default_send(tid, c) do
    t = PoliankaWeb.Read.timeout([])

    with {:ok, _} <- PoliankaWeb.Read.ensure_topic(tid, t) do
      case Polianka.Topic.command(tid, c, t) do
        {:ok, %{"id" => id}} -> {:ok, id}
        {:error, e} -> {:error, e}
        other -> {:error, other}
      end
    end
  catch
    :exit, {:timeout, _} -> {:error, :timeout}
    :exit, r -> {:error, {:exit, r}}
  end

  defp dec(v) when is_binary(v),
    do:
      (case JSON.decode(v) do
         {:ok, x} -> x
         _ -> nil
       end)

  defp dec(v), do: v
end
