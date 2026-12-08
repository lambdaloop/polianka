defmodule Polianka.Edge.Runtime do
  @moduledoc """
  The edge's command handler (spec §3, §5, §7): applies core commands routed over
  the EdgeLink (`EdgeLink.Client` option `command_handler: Polianka.Edge.Runtime.handler()`)
  to this edge's jcode sessions, and keeps a durable registry of them.

  Ops (`cmd["op"]`):

    * `spawn` - `session`, `topic`, `role` (default worker), `name`, `parent`,
      `spawn` (task context done_when access), `model`, `thinking`. Takes a worktree
      from the `Polianka.Worktrees` spare pool (workers, when `:repo` is set),
      starts `Session.Supervisor.start/1` with the role prompt as
      `system_prompt_append`, then sends the task card as the first message.
    * `rpc` / `send` - `session` (or `node`), `rpc: %{type, message}` (or the fields at
      top level, or under `args`): `prompt`, `follow_up` (queued when busy), `steer`
      (jcode soft_interrupt when busy), `abort` (jcode cancel), `set_model`
      (`provider`/`modelId` or `model`, plus `level`), `set_thinking_level` (`level`).
    * `set_model` - as the rpc type of the same name.
    * `answer_ask` - `ask`, `option` | `text` | `answers`: answers a pending jcode
      question, else delivers `[polianka answer] ...` as a message (TS asks.ts).
    * `broker_answer` - `ask`, `option` (`once` | `once_lift` | `topic24` | `deny`), `approver`: Lili's
      answer to a broker card, applied to this edge's `Polianka.Broker` (`Broker.Glue.answer/4`).
    * `complete_session` - stops the session, publishes `session.completed`.
    * `kill` - stops the session, publishes `session.stopped`.
    * `resume` - restarts a stopped session or resumes an errored one.
    * `release` - stops a session (daemon reaped) and marks it `released`.

  Topic.Server's native routing sends `%{"op", "node", "topic", "args"}`; `node`
  is the session id.

  `EdgeLink.Client` runs the handler synchronously in its loop, so `handle/2` only
  validates and records (a call to the command's topic edge, at most #{5_000} ms) and returns
  `%{"accepted" => true}`; worktree, daemon start and message delivery run in
  tasks under `Polianka.Tasks`.

  This module is the facade (step 10: the old runtime process is gone). The edge is a supervision tree,
  `Polianka.Edge.Node`: `Node.Env` (runtime.db handle, mirror ETS, autonomy), `SessionTable` (the rows), a
  `Topics` dynamic supervisor of `TopicSup`s (each with one `TopicEdge`, its topic root and hosts), `Node.Tick`
  (the 30 s probes) and `Node.Boot`. `Router` picks the topic edge of a command; the helpers the edge modules share
  live in `Runtime.Ops`.

  Registry: `kv["s:<sid>"]` rows in its own sqlite file (`:db`, default
  `<root>/runtime.db`; edge.db is held EXCLUSIVE by the link client). On start,
  live sessions are reattached with `Session.Boot.reattach/2` (staggered) from
  the registry only, never by scanning worktrees.

  Lifecycle events go to the core through `EdgeLink.Client.publish/4` (the path
  Session.Server's own events use): `session.status` (running) after a start,
  `session.resumed`, `session.stopped`, `session.completed`, and `session.status`
  `errored` when a spawn fails.
  """
  alias Polianka.Edge.{Node, Router, SessionTable}
  alias Polianka.Edge.Runtime.{Cmd, Confirm, Mirror, Ops, Roots, Rpc, Sessions}
  import Polianka.Edge.Runtime.Mirror, only: [inflight: 4, mirror_for: 1]
  import Polianka.Edge.Runtime.Util, only: [sid: 1]

  @call_ms 5_000

  @doc false
  def call_ms, do: Polianka.Config.get(:runtime_call_ms) || @call_ms

  # ------------------------------------------------------------ API

  @doc """
  Options: `:name` (default `#{inspect(__MODULE__)}`), `:root` (state dir, required),
  `:db`, `:edge`, `:jcode_bin`, `:home` (jcode home, default `<root>/home`), `:run`
  (daemon run dir, default `<root>/run`), `:repo` (git checkout: workers get a
  worktree from its spare pool under `:worktrees_dir`), `:cwd` (cwd without a
  repo), `:prompts_dir`, `:policy` (merged into each session's policy),
  `:session_opts` (extra Session.Server opts), `:boot` (reattach at start, default
  true), `:boot_opts` (Session.Boot opts), and for tests `:start`, `:stop`,
  `:session` (module with `send_message/2 answer/2 request/2 resume/1 info/1`),
  `:publish` (fun sid, topic, ev), `:worktree` (fun repo, dest, branch -> {:ok, path}).
  Starts the edge node supervisor under `:name`.
  """
  defdelegate start_link(opts), to: Node
  defdelegate child_spec(opts), to: Node

  @doc "The `EdgeLink.Client` `:command_handler` fun for `server`."
  # an external capture for the default server survives hot code loads; a closure
  # would point at purged code after two reloads of this module (badfun)
  def handler(server \\ __MODULE__)
  def handler(__MODULE__), do: &__MODULE__.handle/1
  def handler(server), do: fn cmd -> handle(server, cmd) end

  @doc "G24: the files tools' `:auto_add` hook (sid, rel, note -> text | nil)."
  def auto_add(server \\ __MODULE__, sid, entry, note) do
    case handle(server, %{"op" => "auto_add", "session" => sid, "args" => %{"entry" => entry, "note" => note}}) do
      %{"text" => t} when is_binary(t) -> t
      _ -> nil
    end
  catch
    _, _ -> nil
  end

  @doc "Apply one command. Returns quickly: `%{\"accepted\" => true, ...}` or `%{\"accepted\" => false, \"error\" => ...}`."
  def handle(server \\ __MODULE__, cmd) do
    case Roots.sync_rpc(cmd) do
      nil ->
        case Mirror.fast_message(server, cmd) do
          {:ok, reply} -> reply
          :miss -> via_edge(server, cmd)
        end

      r ->
        Rpc.sync(server, cmd, r)
    end
  catch
    # The topic edge was busy for the whole call. The call stays in its mailbox and is applied when it gets to
    # it, so a message is never "not sent": it is queued, and the hub shows it queued until the session
    # confirms it.
    :exit, {:timeout, _} -> timed_out(server, cmd)
    :exit, e -> %{"accepted" => false, "error" => "runtime unavailable: #{inspect(e, limit: 5)}"}
  end

  defp via_edge(server, cmd) do
    r = Cmd.call_cmd(server, cmd)

    if cmd["op"] == "resume" and cmd["wait"] != false and match?(%{"accepted" => true}, r),
      do: Sessions.await_start(server, sid(cmd), r, Map.get(cmd, "wait_ms", 30_000)),
      else: r
  end

  @doc false
  def timed_out(server, cmd) do
    cond do
      message_cmd?(cmd) ->
        Map.merge(
          %{
            "accepted" => true,
            "queued" => true,
            "session" => sid(cmd),
            "detail" => "queued: the runtime is busy, delivering as soon as it is free"
          },
          Confirm.waiting("runtime_busy")
        )

      match?(%{"type" => t} when t in ["set_model", "set_thinking_level"], Roots.sync_rpc(cmd)) ->
        # the choice is applied (and recorded for the next start) once the topic edge is free
        inflight(mirror_for(server), cmd, :inc, Router.topic_for(Router.inst(server), cmd))
        Router.cast(server, cmd, {:cmd_async, cmd})

        %{
          "accepted" => true,
          "queued" => true,
          "session" => sid(cmd),
          "detail" => "queued: the runtime is busy, applying the switch as soon as it is free"
        }

      # a model list read writes nothing, so a retry is safe: say it did not answer, rather than a queued success
      # with no models (the hub read that as "no model list")
      read_cmd?(cmd) ->
        %{"accepted" => false, "error" => "jcode did not answer the model list in time, try again"}

      true ->
        # the call is still in the topic edge's mailbox and will run: answering "failed, try again" made a
        # retry start a second relaunch or write
        %{
          "accepted" => true,
          "queued" => true,
          "session" => sid(cmd),
          "detail" =>
            "queued: the runtime is busy (no answer in #{call_ms()} ms), the command runs when it is free: do not repeat it"
        }
    end
  end

  defp read_cmd?(cmd), do: match?(%{"type" => "get_available_models"}, Roots.sync_rpc(cmd))

  @doc false
  # Lili's / an agent's text for a session (not a control rpc)
  def message_cmd?(%{"op" => op} = c) when op in ["rpc", "send"] do
    r = c["rpc"] || get_in(c, ["args", "rpc"]) || c["args"] || c
    is_map(r) and r["type"] in ["prompt", "follow_up", "steer", nil] and is_binary(r["message"])
  end

  def message_cmd?(_), do: false

  @doc "Registry: session id -> spec map, as the session table has it now (no waiting for the topic edges)."
  def sessions, do: sessions_from(SessionTable.table_of(__MODULE__), __MODULE__)

  # an explicit server first waits for every topic edge to apply what it was sent, so the reply also means every
  # earlier command was applied
  def sessions(__MODULE__), do: sessions()

  def sessions(server) do
    Router.barrier(server, @call_ms)
    sessions_from(SessionTable.table_of(server), server)
  end

  defp sessions_from(nil, server), do: exit({:noproc, {__MODULE__, :sessions, [server]}})
  defp sessions_from(tab, _server), do: SessionTable.all(tab)

  @doc "One session row (no waiting)."
  def session_row(server \\ __MODULE__, sid), do: SessionTable.get(SessionTable.table_of(server), sid)

  @doc "J29: deliver a root custom message (`msg_id`, `customType`, `content`, `triggerTurn`) to a session."
  def deliver_custom(server \\ __MODULE__, sid, f),
    do: Router.call(server, {:sid, sid}, {:custom_deliver, sid, f}, @call_ms)

  @doc "C12: register a process node (`name`, `mode`, `parent`, `process`); returns its id."
  def register_process(server \\ __MODULE__, spec) do
    Router.call(server, %{"parent" => spec["parent"], "topic" => spec["topic"]}, {:register_process, spec}, @call_ms)
  end

  @doc "C12: update a process node's status."
  def process_status(server \\ __MODULE__, sid, status, detail, proc),
    do: Router.call(server, {:sid, sid}, {:process_status, sid, status, detail, proc}, @call_ms)

  # ------------------------------------------------------------ test helpers

  @doc "The state of topic `topic`'s edge (what `:sys.get_state/1` showed of the old runtime process, per topic)."
  def topic_state(server \\ __MODULE__, topic) do
    {:ok, pid} = Router.edge(server, {:topic, topic})
    :sys.get_state(pid)
  end

  @doc "Run one node tick now (probes of every topic edge and the node-wide build probe), then wait for the edges."
  def tick(server \\ __MODULE__), do: Polianka.Edge.Node.Tick.tick_now(Router.inst(server))

  @doc "Send `msg` to topic `topic`'s edge process (what a topic's root, host or timer sends it)."
  def edge_send(server \\ __MODULE__, topic, msg) do
    {:ok, pid} = Router.edge(server, {:topic, topic})
    send(pid, msg)
  end

  @doc "Replace the state of topic `topic`'s edge by `fun.(state)`."
  def replace_topic_state(server \\ __MODULE__, topic, fun) do
    {:ok, pid} = Router.edge(server, {:topic, topic})
    :sys.replace_state(pid, fun)
  end

  # ------------------------------------------------------------ shared helpers (see Runtime.Ops)

  defdelegate publish(st, s, type, payload), to: Ops
  defdelegate put(st, s), to: Ops
  defdelegate update(st, sid, attrs), to: Ops
  defdelegate run(st, f), to: Ops
  defdelegate mod(st), to: Ops
  defdelegate start_fun(o), to: Ops
  defdelegate stop_fun(o), to: Ops
  defdelegate release_fun(o), to: Ops
  defdelegate background(f), to: Ops
  defdelegate clean_tmp_after(st, s, why), to: Ops
  defdelegate delivery_failed(st, s, c, cid), to: Ops
  defdelegate root_children(st, topic), to: Ops
  defdelegate child_role(s), to: Ops
  defdelegate custom_send(m, sid, text, trigger?), to: Polianka.Edge.TopicEdge.Host
  defdelegate host_note(st, m, sid, text, wake?), to: Polianka.Edge.TopicEdge.Host
  defdelegate boot_children(st), to: Polianka.Edge.TopicEdge.Boot
  defdelegate rpc_requests(a0), to: Polianka.Edge.Runtime.SyncRpc
  defdelegate sync_rpc_result(a0, a1, a2), to: Polianka.Edge.Runtime.SyncRpc
  defdelegate grant_answer?(a), to: Confirm

  defdelegate access_added(a0, a1), to: Polianka.Edge.Runtime.Sessions
  defdelegate applied_notice(a0), to: Polianka.Edge.Runtime.Sessions
  defdelegate capabilities(), to: Polianka.Edge.Runtime.Launch
  defdelegate child_home(a0, a1), to: Polianka.Edge.Runtime.Launch
  defdelegate config_default_model(a0), to: Polianka.Edge.Runtime.Models
  defdelegate default_run(a0), to: Polianka.Edge.Runtime.Launch
  defdelegate dyn_sig(a0), to: Polianka.Edge.Runtime.Launch
  defdelegate host_dev_dir(a0, a1), to: Polianka.Edge.Runtime.Roots
  defdelegate host_repo(a0, a1), to: Polianka.Edge.Runtime.Roots
  defdelegate human_actor?(a0), to: Polianka.Edge.Runtime.Sessions
  defdelegate kickoff?(a0), to: Polianka.Edge.Runtime.Sessions
  defdelegate launch_effort(a0), to: Polianka.Edge.Runtime.Models
  defdelegate launch_effort(a0, a1), to: Polianka.Edge.Runtime.Models
  defdelegate named_children(a0, a1, a2, a3), to: Polianka.Edge.Runtime.Sessions
  defdelegate notes_prefix(a0), to: Polianka.Edge.Runtime.Notes
  defdelegate pin_effort(a0, a1), to: Polianka.Edge.Runtime.Models
  defdelegate put_refresh(a0, a1), to: Polianka.Edge.Runtime.Launch
  defdelegate read_config(a0), to: Polianka.Edge.Runtime.Models
  defdelegate root(a0), to: Polianka.Edge.Runtime.Roots
  defdelegate root(a0, a1), to: Polianka.Edge.Runtime.Roots
  defdelegate root_after_turn(a0, a1, a2), to: Polianka.Edge.Runtime.Roots
  defdelegate root_extra(a0, a1, a2, a3, a4), to: Polianka.Edge.Runtime.Roots
  defdelegate routing_children(a0, a1), to: Polianka.Edge.Runtime.Answers
  defdelegate shared_run?(a0, a1), to: Polianka.Edge.Runtime.Restarts
  defdelegate studio_checkpoint(a0), to: Polianka.Edge.Runtime.Sessions
  defdelegate studio_checkpoint(a0, a1), to: Polianka.Edge.Runtime.Sessions
  defdelegate studio_opened(a0, a1), to: Polianka.Edge.Runtime.Sessions
  defdelegate studio_opened(a0, a1, a2), to: Polianka.Edge.Runtime.Sessions
  defdelegate switch_reply_ms(), to: Polianka.Edge.Runtime.Rpc
  defdelegate turn_ended(a0), to: Polianka.Edge.Runtime.Sessions
  defdelegate turn_ended(a0, a1), to: Polianka.Edge.Runtime.Sessions
  defdelegate turn_started(a0), to: Polianka.Edge.Runtime.Sessions
  defdelegate turn_started(a0, a1), to: Polianka.Edge.Runtime.Sessions
  defdelegate with_prompt_refresh(a0, a1, a2), to: Polianka.Edge.Runtime.Launch
  defdelegate work(a0, a1), to: Polianka.Edge.Runtime.Sessions
  defdelegate work(a0, a1, a2), to: Polianka.Edge.Runtime.Sessions
  defdelegate workdir(a0, a1, a2), to: Polianka.Edge.Runtime.Launch
  defdelegate worktree_dirs(a0, a1, a2), to: Polianka.Edge.Runtime.Launch
  defdelegate write_task_md(a0, a1), to: Polianka.Edge.Runtime.Launch
  defdelegate write_task_md(a0, a1, a2), to: Polianka.Edge.Runtime.Launch
  defdelegate write_task_md(a0, a1, a2, a3), to: Polianka.Edge.Runtime.Launch
end
