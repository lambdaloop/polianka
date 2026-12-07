defmodule Polianka.Edge.TopicEdge.Calls do
  @moduledoc """
  The synchronous calls a topic edge answers (step 10): commands, session views, host callbacks, custom delivery and process nodes.
  """
  alias Polianka.Edge.Runtime.{Cmd, Defer, Launch, Models, Roots, Rpc, Sessions}
  alias Polianka.Edge.TopicEdge.Host
  alias Polianka.Jcode.Effort
  import Polianka.Edge.Runtime.Mirror
  import Polianka.Edge.Runtime.Ops
  import Polianka.Edge.Runtime.Util

  @live ~w(starting live)

  @doc false
  def call(msg, from, st), do: do_call(msg, from, st)

  defp do_call({:root, topic}, _f, st), do: {:reply, st.roots[topic], st}

  # a command whose answer needs slow IO comes back as {:defer, key}: it is answered from its job (Defer)
  defp do_call({:cmd, cmd}, from, st) when is_map(cmd) do
    cmd = Map.put(cmd, "_defer", true)
    {reply, st} = Cmd.timed(Cmd.cmd_label(cmd), Cmd.cmd_caller(cmd), fn -> Cmd.apply_guarded(cmd, st) end)
    inflight(st.mirror, cmd, :dec, st.topic)
    Defer.settle(reply, st, from)
  end

  defp do_call({:cmd, _}, _f, st), do: {:reply, err("bad command"), st}

  defp do_call({:start_view, sid}, _f, st), do: {:reply, {mod(st), get_in(row(st, sid), ["status"])}, st}

  defp do_call({:studio_checkpoint, sid}, _f, st) do
    case Sessions.studio_cwd(st, sid) do
      cwd when is_binary(cwd) -> {:reply, {:snap, cwd}, update(st, sid, %{"studio_open" => "pending"})}
      _ -> {:reply, :none, st}
    end
  end

  # a synchronous rpc (model catalog, model / thinking switch) runs in the caller: the session to ask. A switch
  # marks the row before it goes out, so a reconnect check that read the row earlier never sends older values after it
  defp do_call({:live_session, cmd}, f, st) do
    # records lane B, switch "new": a model / thinking switch is a pick record, run as a command (no direct send)
    if Polianka.Records.Settings.record_switch?(st, Roots.sync_rpc(cmd)),
      do: {:reply, :record, st},
      else: old_live_session(cmd, f, st)
  end

  defp do_call(msg, f, st), do: do_call_2(msg, f, st)

  defp old_live_session(cmd, _f, st) do
    case live_session_reply(st, cmd) do
      {:ok, sid, _m, _s} = ok ->
        if Rpc.switch_type?(Roots.sync_rpc(cmd)),
          do: {:reply, ok, update(st, sid, Models.picked(%{}))},
          else: {:reply, ok, st}

      other ->
        {:reply, other, st}
    end
  end

  defp live_session_reply(st, cmd) do
    sid = sid(cmd)

    case row(st, sid) do
      nil ->
        {:error, err("unknown session #{inspect(sid)}")}

      # a model / thinking choice for a session not running is recorded for its next start
      %{"status" => s} when s not in @live ->
        if match?(%{"type" => t} when t in ["set_model", "set_thinking_level"], Roots.sync_rpc(cmd)),
          do: :record,
          else: {:error, err("session #{sid} is #{s}")}

      _ ->
        {:ok, sid, mod(st), row(st, sid)}
    end
  end

  # a switch the picker sent to a live session, once jcode accepted it: the session keeps the level it runs
  defp do_call_2({:stored_choice, sid, choice, origin}, _f, st) do
    case row(st, sid) do
      nil ->
        {:reply, :ok, st}

      s ->
        st = update(st, sid, choice)
        publish(st, s, "session.status", choice)
        # the effort log names the model the session runs after the switch, not the one it ran before
        if choice["thinking"],
          do: Models.log_effort(st, row(st, sid) || s, Effort.wire(choice["thinking"]), origin, "ok")

        {:reply, :ok, st}
    end
  end

  # a pick jcode parked for its next request: a relaunch resend must not undo it

  defp do_call_2({:settle_switch, sid, kind, res, attrs}, _f, st), do: settle_switch(st, sid, kind, res, attrs)

  defp do_call_2({:host_who, sid}, _f, st) do
    reply =
      case row(st, sid) do
        nil ->
          nil

        s ->
          mode = s["mode"] || get_in(s, ["spawn", "mode"]) || "build"
          %{name: s["name"] || sid, mode: mode, manager: s["role"] in ["manager", "root"], topic: s["topic"]}
      end

    {:reply, reply, st}
  end

  defp do_call_2(msg, f, st), do: do_call_2_2(msg, f, st)

  defp do_call_2_2({:host_wake, owner, text, deadline}, f, st) do
    # the caller gave up at its deadline and holds the wake as pending: applying it now would send it twice
    if System.monotonic_time(:millisecond) > deadline,
      do: {:reply, :pending_resume, st},
      else: do_call_2_2({:host_wake, owner, text}, f, st)
  end

  defp do_call_2_2({:host_wake, owner, text}, _f, st) do
    if Roots.live?(st, owner) and Sessions.held?(st, owner),
      do: {:reply, :delivered, Sessions.hold_input(st, owner, text, true)},
      else: Host.host_wake(st, owner, text)
  end

  defp do_call_2_2({:parked_send, sid, text}, _f, st), do: Polianka.Edge.Runtime.Parked.send_now(st, sid, text)

  defp do_call_2_2({:host_owner, o}, _f, st) do
    reply =
      case row(st, o) do
        %{"status" => s, "parent" => p} when s not in @live and is_binary(p) ->
          if Roots.live?(st, p), do: {p, "stopped"}, else: {o, nil}

        _ ->
          {o, nil}
      end

    {:reply, reply, st}
  end

  defp do_call_2_2(msg, f, st), do: do_call_3(msg, f, st)

  # a switch sent while jcode was connecting: queued, then settled with jcode's answer and its read-back
  defp settle_switch(st, sid, kind, res, attrs) do
    case row(st, sid) do
      nil ->
        {:reply, :ok, st}

      s ->
        if res == :queued,
          do: Models.settle_queued(st, s, kind, attrs),
          else: Models.settle_done(st, s, kind, res, attrs)

        {:reply, :ok, st}
    end
  end

  # J29 (TS jcode-host deliver): a root-injected custom message, deduped by msg_id; triggerTurn false
  # goes in without a reply (jcode send_message no_reply), else it joins the turn or starts one.
  # The hub gets a custom transcript entry (c_<msg_id>) and an input.delivered ack.
  # credo:disable-for-next-line
  defp do_call_3({:custom_deliver, sid, f}, _f, st) do
    s = row(st, sid)
    id = to_string(f["msg_id"] || "m_#{System.unique_integer([:positive])}")
    seen = (s && s["custom_seen"]) || []

    cond do
      s == nil ->
        {:reply, {:error, :unknown_session}, st}

      id in seen ->
        {:reply, {:ok, %{"msg_id" => id, "dup" => true}}, st}

      not Roots.live?(st, sid) ->
        {:reply, {:error, :not_live}, st}

      true ->
        m = mod(st)
        ct = to_string(f["customType"] || f["custom_type"] || "polianka")
        text = Polianka.Notice.compact("[#{ct}] #{f["content"]}")
        run(st, fn -> Host.custom_send(m, sid, text, f["triggerTurn"] != false) end)
        at = DateTime.utc_now() |> DateTime.to_iso8601()
        publish(st, s, "custom", %{"id" => id, "custom_type" => ct, "text" => to_string(f["content"]), "ts" => at})

        publish(
          st,
          s,
          "input.delivered",
          reject_nil(%{"msg_id" => id, "cmd_id" => f["cmd_id"], "at" => at})
          |> Map.put("how", if(f["triggerTurn"] == false, do: "no_reply", else: "steer"))
        )

        {:reply, {:ok, %{"msg_id" => id, "at" => at}},
         update(st, sid, %{"custom_seen" => Enum.take(seen ++ [id], -200)})}
    end
  end

  defp do_call_3(msg, f, st), do: do_call_3_2(msg, f, st)

  defp do_call_3_2({:host_cwd, o}, _f, st), do: {:reply, get_in(row(st, o), ["cwd"]), st}

  # watch checks and log reads for session `o` (bug review HIGH/MED): its sandbox input (nil when it
  # runs unsandboxed) and the folders it may read; nil when unknown or the sandbox can't be resolved
  defp do_call_3_2({:host_scope, o}, from, st) do
    {reply, st} = Defer.start(st, fn -> {:done, Launch.host_scope(st, o)} end, {Launch, :host_scoped, []})
    Defer.settle(reply, st, from)
  end

  # while the topic's root (and with it the hosts) is starting, the caller waits for the start instead of reading nil
  defp do_call_3_2({:hosts, topic}, from, st), do: Roots.hosts_call(st, topic, from)

  # an access or action answer waits for the topic's root (started when it is not running)
  defp do_call_3_2({:root_for_answer, topic}, from, st), do: Roots.root_for_answer(st, topic, from)

  # C12 (TS children.ts registerProcess): a process node under `parent`; a stopped one with the
  # same name+parent is reused (working, "starting") instead of a new node
  defp do_call_3_2({:register_process, spec}, _f, st) do
    parent = spec["parent"]

    prev =
      Enum.find(
        Map.values(rows(st)),
        &(&1["kind"] == "process" and &1["name"] == spec["name"] and &1["parent"] == parent)
      )

    case prev do
      %{} = s -> reuse_process(st, s, spec)
      nil -> new_process(st, spec, parent)
    end
  end

  defp do_call_3_2(msg, f, st), do: do_call_3_3(msg, f, st)

  defp do_call_3_3(msg, f, st), do: do_call_4(msg, f, st)

  defp reuse_process(st, s, spec) do
    s =
      Map.merge(s, %{"status" => "working", "status_detail" => "starting", "process" => spec["process"]})
      |> Map.delete("stopped_at")

    st = put(st, s)

    publish(st, s, "session.status", %{
      "status" => "working",
      "status_detail" => "starting",
      "process" => spec["process"]
    })

    {:reply, s["id"], st}
  end

  defp new_process(st, spec, parent) do
    topic = get_in(row(st, parent), ["topic"]) || spec["topic"]
    id = "p_" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)

    s = %{
      "id" => id,
      "kind" => "process",
      "role" => "process",
      "name" => spec["name"],
      "mode" => spec["mode"],
      "parent" => parent,
      "topic" => topic,
      "status" => "working",
      "status_detail" => "starting",
      "process" => spec["process"]
    }

    st = put(st, s)

    publish(st, s, "session.spawned", %{
      "session" => s,
      "task_card_ref" => nil,
      "task_excerpt" => nil,
      "actor" => "human",
      "via" => "treevee"
    })

    publish(st, s, "session.status", %{"status" => "working", "status_detail" => "starting"})
    {:reply, id, st}
  end

  # C12 (TS children.ts processStatus)
  defp do_call_4({:process_status, sid, status, detail, proc}, _f, st) do
    case row(st, sid) do
      %{"kind" => "process"} = s ->
        detail = detail && String.slice(to_string(detail), 0, 120)
        attrs = %{"status" => status, "status_detail" => detail}

        attrs =
          if status == "stopped",
            do: Map.put(attrs, "stopped_at", DateTime.utc_now() |> DateTime.to_iso8601()),
            else: attrs

        attrs = if is_map(proc), do: Map.put(attrs, "process", Map.merge(s["process"] || %{}, proc)), else: attrs
        st = update(st, sid, attrs)
        publish(st, s, "session.status", attrs)
        {:reply, :ok, st}

      _ ->
        {:reply, {:error, :unknown}, st}
    end
  end

  defp do_call_4(msg, _f, st), do: {:reply, {:error, {:unknown_call, elem_tag(msg)}}, st}

  defp elem_tag(msg) when is_tuple(msg), do: elem(msg, 0)
  defp elem_tag(msg), do: msg
end
