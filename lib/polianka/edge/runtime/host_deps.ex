defmodule Polianka.Edge.Runtime.HostDeps do
  @moduledoc """
  Production deps for the per-topic host libraries the edge runtime starts
  (`Polianka.Actions.Server`, `Polianka.Watches`, `Polianka.Jobs`), as external captures
  (`&Mod.fun/arity`) so a hot reload never leaves a stale fun behind.

  Every callback is keyed by a session id: the runtime that owns the session is found in
  `Polianka.Registry` under `{:edge_rt_sid, sid}` (registered by `Polianka.Edge.Runtime`),
  and events and messages go through it (its `publish` and its session module), exactly
  like the runtime's own lifecycle events and deliveries. Without an owning runtime,
  events fall back to `Polianka.Broker.Glue.publish/5` and deliveries are dropped.
  """
  require Logger

  alias Polianka.Actions.Defaults
  alias Polianka.Edge.Runtime
  alias Polianka.Topic.Store, as: TopicStore

  @call_ms 2_000

  @doc "Deps for `Polianka.Actions.Server` (`deps:` option)."
  def actions do
    Map.merge(Defaults.deps(), %{
      emit: &__MODULE__.emit/4,
      note: &__MODULE__.note/3,
      manager_line: &__MODULE__.manager_line/2,
      post: &__MODULE__.post/2,
      who: &__MODULE__.who/1,
      restart_root: &__MODULE__.restart_root/2,
      # the topic's standing action grants (edge projection of grant.changed), incl. the settings all-actions grant
      grants: &Defaults.grants/1
    })
  end

  @doc """
  Callbacks for `Polianka.Watches` (`cfg:` option) of `topic`'s hub; `extra` overrides (plain values only).
  The records store is the topic's own topic.db when it has one (a topic node), else the hub's store.
  """
  def watches(extra \\ %{}, topic \\ nil) do
    Map.merge(
      %{
        emit: &__MODULE__.emit/4,
        wake: &__MODULE__.wake/4,
        resolve_owner: &__MODULE__.resolve_owner/1,
        owner_name: &__MODULE__.owner_name/1,
        default_cwd: &__MODULE__.cwd_of/1,
        scope_of: &__MODULE__.scope_of/1,
        guard_config: &__MODULE__.guard_config/1,
        manager_line: &__MODULE__.manager_line/2,
        sandboxed: sandboxed?(),
        # c11 wait_session reads the other session here; the records store lets the watch switch (lane J) apply
        # (no switch record keeps every watch old)
        session_status: &__MODULE__.session_status/2,
        owner_state: &__MODULE__.owner_state/1,
        records_store: records_store(topic)
      },
      Map.new(extra || %{})
    )
  end

  # ------------------------------------------------------------ callbacks

  @doc "Publish a hub event for session `node` through its runtime."
  def emit(type, node, payload, takeaway) do
    case rt(node) do
      nil -> Polianka.Broker.Glue.publish(node, nil, type, payload || %{}, takeaway)
      pid -> GenServer.cast(pid, {:host_publish, node, type, payload || %{}, takeaway})
    end

    :ok
  end

  @doc "Adopt the model or level jcode reports into the stored row of `sid` (a relaunch replays what jcode runs)."
  def adopt(sid, attrs) when is_binary(sid) and map_size(attrs) > 0 do
    if pid = rt(sid), do: GenServer.cast(pid, {:host_adopt, sid, attrs})
    :ok
  end

  def adopt(_sid, _attrs), do: :ok

  @doc """
  Session `sid` connected to jcode (`how`: launched, reused, ...): its runtime checks jcode runs the row's model and
  effort. Called from the session process: the runtime sends it `{:model_hold_done, ref}` once that check is done, and
  the session holds its prompts until then. Returns the ref, or nil when there is no runtime (nothing to wait for).
  """
  def connected(sid, how) when is_binary(sid) do
    if pid = rt(sid) do
      ref = make_ref()
      GenServer.cast(pid, {:host_connected, sid, how, {self(), ref}})
      ref
    end
  end

  @doc "Deliver a note to `sid`; `wake?` false only reaches a busy session (as a soft steer)."
  def note(sid, text, wake?) do
    if pid = rt(sid), do: GenServer.cast(pid, {:host_note, sid, text, wake?})
    :ok
  end

  @doc "Tell `sid` a queued tool call was refused: steered into a running turn, a message when idle."
  def refusal(sid, text) do
    if pid = rt(sid), do: GenServer.cast(pid, {:host_note, sid, text, :steer})
    :ok
  end

  @doc "R46 (TS onLanded): a worktree landed on main; tell the topic's manager it is deployable."
  def landed(r) do
    text = landed_text(r)
    if is_binary(r[:node]), do: manager_line(r[:node], text)
    :ok
  end

  def landed_text(r) do
    sha = String.slice(to_string(r[:sha]), 0, 10)
    tests = if r[:tests] in [nil, ""], do: "", else: "; tests: #{r[:tests]}"

    "[polianka] #{r[:name] || r[:node]} landed worktree #{r[:worktree] || r[:name]} on #{r[:main] || "main"}: #{sha} " <>
      "(#{r[:commits] || 0} commits, #{length(List.wrap(r[:files]))} files, #{r[:lines] || 0} lines#{tests}). " <>
      "It is deployable: hub_action deploy #{sha}."
  end

  @doc """
  A line about `sid` for its topic's manager (TS managerLine): queued on the topic's
  `Polianka.Root.Server` (coalesced, flushed into the manager's next turn); failures, rejections
  and "not run" wake it. Without a root (TS-hosted or not started) the line is dropped.
  """
  def manager_line(sid, text) do
    with %{topic: t} when is_binary(t) <- who(sid),
         pid when is_pid(pid) <- Polianka.Locality.root_server(t) do
      needs = Regex.match?(~r/fail|reject|not run|error|denied|timed out/i, to_string(text))
      key = "line:#{sid}:" <> (:crypto.hash(:sha, to_string(text)) |> Base.encode16(case: :lower) |> binary_part(0, 8))

      try do
        Polianka.Root.Server.line(pid, key, text, needs)
      catch
        :exit, _ -> :ok
      end
    end

    :ok
  end

  @doc "A post (`post.created`) by `sid`; returns its id."
  def post(attrs, sid) do
    id = "p" <> Polianka.Tools.Id.ulid()
    attrs = attrs |> Kernel.||(%{}) |> Map.new(fn {k, v} -> {to_string(k), v} end) |> with_blobs()
    emit("post.created", sid, Map.put(attrs, "id", id), attrs["takeaway"])
    id
  end

  # attachment paths (an action's log) are stored as blobs like a session's hub_post; one that can't be
  # (missing, too large, store down) stays a plain path entry and the warning says why
  @doc false
  def with_blobs(%{"attachments" => [_ | _] = list} = attrs) do
    Map.put(attrs, "attachments", Enum.map(list, &blob_one/1))
  end

  def with_blobs(attrs), do: attrs

  defp blob_one(a) do
    case Polianka.Tools.Attachments.prepare(%{}, %{"attachments" => [a]}) do
      {:ok, %{"attachments" => [x]}} ->
        x

      other ->
        Logger.warning("host post: attachment kept without bytes: #{inspect(other)}")
        a
    end
  end

  def who(sid), do: call(sid, {:host_who, sid}, nil)

  @doc "B63/B68: an action with `restart_root` ended well: relaunch the requester's topic manager once."
  def restart_root(sid, why) do
    if pid = rt(sid), do: GenServer.cast(pid, {:host_relaunch_root, sid, why})
    :ok
  end

  @doc "A watch wake for `owner`: `:delivered` when live, else `:pending_resume` (held until `owner_resumed`)."
  def wake(owner, text, _details, mode) do
    # a call that times out against a busy edge is taken as pending by the caller, so the edge must not apply it
    # later too (the wake would go out again when the owner resumes): the message carries its deadline
    deadline = System.monotonic_time(:millisecond) + @call_ms
    call(owner, {:host_wake, owner, text, deadline, mode}, :pending_resume)
  end

  def resolve_owner(owner), do: call(owner, {:host_owner, owner}, {owner, nil})

  def owner_name(owner), do: (who(owner) || %{})[:name] || owner

  # a busy edge is not an unknown session: the watch is refused to be registered again, not given $HOME as its cwd
  def cwd_of(owner) do
    case rt(owner) do
      nil ->
        System.user_home!()

      pid ->
        try do
          GenServer.call(pid, {:host_cwd, owner}, @call_ms) || System.user_home!()
        catch
          :exit, _ ->
            raise ArgumentError, "busy: the session's runtime did not answer in time; register the watch again"
        end
    end
  end

  @doc """
  What watch checks and log reads of session `owner` may touch: `{:ok, %{sandbox: input | nil, roots: [path]}}`
  (sandbox nil: the session itself runs unsandboxed), or `{:error, why}` naming why it is unknown (a sandboxed
  check is then refused with that reason). `{:timeout, why}` means the session's runtime did not answer in time:
  a watch may then reuse the last good scope for up to 10 min (see Polianka.Watches.Watch).
  """
  def scope_of(nil), do: {:error, "the watch has no owner session"}

  def scope_of(owner) do
    case rt(owner) do
      nil -> {:error, "the hub holds no runtime for session #{owner} (not registered)"}
      pid -> GenServer.call(pid, {:host_scope, owner}, 10_000)
    end
  catch
    :exit, _ -> {:timeout, "the session's runtime did not answer within 10 s"}
  end

  def guard_config(g), do: get_in(Polianka.Config.get(:watch_guards) || %{}, [g])

  @ended ~w(killed stopped failed errored released archived)

  @doc """
  c11 wait_session: the state of session `sid` from its runtime's row, `{:ok, %{"state", "report"}}`. `"done"`
  when it completed or paused having settled its work, `"ended"` when it stopped otherwise, else the row's status
  (`live`, `starting`, `paused`, ...). `{:error, why}` when no runtime holds the session.
  """
  def session_status(sid, _owner) when is_binary(sid) do
    with pid when is_pid(pid) <- rt(sid),
         %{} = row <- Runtime.session_row(pid, sid) do
      {:ok, %{"state" => status_state(row), "report" => to_string(row["outcome"] || row["status_reason"] || "")}}
    else
      _ -> {:error, "the hub holds no runtime for session #{sid}"}
    end
  end

  def session_status(_sid, _owner), do: {:error, "no session named"}

  @doc """
  The state of owner session `sid` for the watch sweep: `:completed` or `:ended` from its row's status, `:live` for any
  other status (a session paused on a watch included), `:gone` when no runtime on this edge holds it.
  """
  def owner_state(sid) when is_binary(sid) do
    with pid when is_pid(pid) <- rt(sid),
         %{} = row <- Runtime.session_row(pid, sid) do
      case row["status"] do
        "completed" -> :completed
        s when s in @ended -> :ended
        _ -> :live
      end
    else
      _ -> :gone
    end
  end

  def owner_state(_sid), do: :live

  @doc false
  def status_state(%{"status" => "completed"}), do: "done"
  def status_state(%{"status" => "paused", "status_reason" => "settled"}), do: "done"
  def status_state(%{"status" => s}) when s in @ended, do: "ended"
  def status_state(%{"status" => s}) when is_binary(s), do: s
  def status_state(_), do: "unknown"

  # ------------------------------------------------------------ helpers

  @doc "The runtime owning session `sid`, or nil."
  def rt(sid) when is_binary(sid) do
    case Registry.lookup(Polianka.Registry, {:edge_rt_sid, sid}) do
      [{pid, _}] -> pid
      _ -> nil
    end
  rescue
    _ -> nil
  end

  def rt(_), do: nil

  defp call(sid, msg, default) do
    case rt(sid) do
      nil -> default
      pid -> GenServer.call(pid, msg, @call_ms)
    end
  catch
    :exit, _ -> default
  end

  # where the topic's watch switch is stored: its topic.db on a topic node (no Polianka.EventStore runs there),
  # else the hub's records store, nil when it is not running (always old)
  defp records_store(topic) do
    if TopicStore.file?(topic),
      do: TopicStore.name(topic),
      else: Process.whereis(Polianka.EventStore) && Polianka.EventStore
  end

  defp sandboxed? do
    Polianka.Sandbox.Session.enabled?()
  rescue
    _ -> false
  end
end
