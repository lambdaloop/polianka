defmodule Polianka.Tools.Ctx do
  @moduledoc """
  Builds the `Polianka.Tools` ctx for a session (jcode `Session.Server` or `Pi.Conn`).

      Polianka.Tools.Ctx.build(session_id, topic, cwd, role, wake: fn handle, result -> ... end)

  * `:outbox` queues the frame durably on the edge link (`EdgeLink.Client.queue_tool/2`).
  * `:core` is a round trip over the edge link (`EdgeLink.Client.tool_req/3`).
  * Without a running `EdgeLink.Client` but with a local core (`Polianka.Topics`; core-only node,
    tests) both call `Polianka.Tools.Dispatch` directly.
  * `:worktree` (hub_worktree / hub_git) runs `Polianka.Tools.Worktree` on this edge, with
    the `Polianka.Worktrees` spare pool for fast create. Options passed through to it:
    `:wt_root`, `:root_sid`, `:lineage`, `:descendant?`, `:emit`, `:owner_pid`, `:on_landed`,
    `:create_wait_ms` (how long a create waits for its repo lane, default 60 s).
  * `:spawn`, `:watch`, `:cache` are not wired yet: those tools fall back to
    core or return an error (see `Polianka.Tools`).

  Every frame gets `"topic"` (ToolReqFrame allows extra keys), so core files the events
  under the session's topic. Options: `:client` (EdgeLink.Client name), `:wake`, `:budget_ms`, `:edge`.
  """
  alias Polianka.EdgeLink.Client
  alias Polianka.Tools.Dispatch

  # who started the turn and Lili's latest words: core's human-input gates (hub_session, hub_delegate) read them
  @gate_keys [:actor, :last_human, :last_settled_at]
  @wt_keys [:wt_root, :root_sid, :lineage, :descendant?, :emit, :owner_pid, :on_landed, :create_wait_ms]

  def build(session_id, topic, cwd, role, opts \\ []) do
    client = Keyword.get(opts, :client, Client)
    topic = to_string(topic || session_id)

    %{
      session_id: to_string(session_id),
      topic: topic,
      cwd: cwd,
      role: role && to_string(role),
      outbox: fn f -> outbox(Map.put_new(f, "topic", topic), client) end,
      core: fn f, t -> core(Map.put_new(f, "topic", topic), t, client) end
    }
    |> put(:wake, opts[:wake])
    |> put(:budget_ms, opts[:budget_ms])
    |> put(:edge, opts[:edge])
    |> put(:client, opts[:client])
    |> then(fn m -> Enum.reduce(@wt_keys ++ @gate_keys, m, &put(&2, &1, opts[&1])) end)
    |> with_hosts()
    |> with_worktree()
  end

  @doc "Wire `:worktree` (hub_worktree / hub_git) to `Polianka.Tools.Worktree` unless set."
  def with_worktree(ctx) do
    base = Map.drop(ctx, [:worktree])
    Map.put_new(ctx, :worktree, fn args -> Polianka.Tools.Worktree.tool(base, args) end)
  end

  @doc """
  Add the topic's host servers on this edge (`Polianka.Edge.Runtime.Hosts`) when running:
  `:actions` (Actions.Server, for hub_action) and `:watches` (Watches hub, for hub_watch /
  hub_watches). Keys already set are kept.
  """
  def with_hosts(%{topic: topic} = ctx) when is_binary(topic) do
    alias Polianka.Edge.Runtime.Hosts

    ctx
    |> put_new(:actions, Hosts.actions(topic) && Hosts.actions_name(topic))
    |> put_new(:watches, Hosts.watches(topic))
    |> put_new(:auto_add, if(Process.whereis(Polianka.Edge.Runtime), do: &Polianka.Edge.Runtime.auto_add/3))
  rescue
    _ -> ctx
  end

  def with_hosts(ctx), do: ctx

  defp put_new(m, _k, nil), do: m
  defp put_new(m, k, v), do: Map.put_new(m, k, v)

  defp put(m, _k, nil), do: m
  defp put(m, k, v), do: Map.put(m, k, v)

  @doc false
  def outbox(f, client) do
    cond do
      alive?(client) ->
        Client.queue_tool(client, f)

      core_local?() ->
        # no edge link (core-only): answer locally, off the caller
        Polianka.Bg.start("core tool #{f["name"] || f["tool"]}", fn -> notify_refused(f, Dispatch.handle(f)) end)
        :ok

      true ->
        {:error, "no edge link"}
    end
  end

  @doc false
  # a queued write refused by core: nobody waits for the reply, so the session is told here
  def notify_refused(f, %{"ok" => false} = res), do: Polianka.Tools.Refused.notify(f, res["text"] || "refused")
  def notify_refused(_f, _res), do: :ok

  @doc false
  def core(f, t, client) do
    cond do
      alive?(client) ->
        case Client.tool_req(client, f, t) do
          {:ok, res} -> res_data(res)
          e -> e
        end

      core_local?() ->
        res_data(Dispatch.handle(f, timeout: t))

      true ->
        {:error, :offline}
    end
  end

  @doc "ToolResFrame -> the `:core` callback result (`{:ok, data} | {:error, text}`)."
  def res_data(%{"ok" => true} = r) do
    d = r["details"] || %{}

    cond do
      d == %{} -> {:ok, r["text"] || ""}
      is_binary(r["text"]) -> {:ok, Map.put(d, "text", r["text"])}
      true -> {:ok, d}
    end
  end

  def res_data(%{} = r), do: {:error, r["text"] || "tool failed"}
  def res_data(other), do: {:error, inspect(other)}

  defp alive?(server), do: Polianka.Locality.local?(server)
  defp core_local?, do: Polianka.Locality.core_local?()
end
