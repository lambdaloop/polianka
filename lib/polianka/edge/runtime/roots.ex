defmodule Polianka.Edge.Runtime.Roots do
  @moduledoc false
  # Moved verbatim from Runtime (step 03): the checks below are disabled for the moved code, split planned in step 16.
  # credo:disable-for-this-file Credo.Check.Readability.MaxLineLength
  # credo:disable-for-this-file Credo.Check.Refactor.CyclomaticComplexity
  # credo:disable-for-this-file Credo.Check.Refactor.ABCSize
  # credo:disable-for-this-file Credo.Check.Refactor.Nesting
  # credo:disable-for-this-file Credo.Check.Refactor.FunctionArity
  # credo:disable-for-this-file Credo.Check.Readability.WithSingleClause
  # credo:disable-for-this-file Credo.Check.Refactor.CondStatements
  # credo:disable-for-this-file Credo.Check.Refactor.MatchInCondition
  # credo:disable-for-this-file Credo.Check.Readability.PreferImplicitTry
  import Polianka.Edge.Runtime.Mirror, only: [row: 2, rows: 1]
  require Logger
  alias Polianka.Broker.Glue, as: BrokerGlue
  alias Polianka.Edge.Commands
  alias Polianka.Edge.Runtime.Defer
  alias Polianka.Edge.Runtime.Restarts
  alias Polianka.Edge.Runtime.Slow
  alias Polianka.Edge.Tick
  alias Polianka.Edge.TopicEdge
  alias Polianka.Jcode.Effort
  alias Polianka.Review.Reviewer
  alias Polianka.Root.Text, as: RootText
  import Polianka.Edge.Runtime.Util
  alias Polianka.Edge.Runtime
  alias Polianka.Edge.Runtime.Answers
  alias Polianka.Edge.Runtime.Hosts
  alias Polianka.Edge.Runtime.JobsFeed
  alias Polianka.Edge.Runtime.Stale

  @sync_types [
    "get_available_models",
    "set_model",
    "set_thinking_level",
    "get_state",
    "get_session_stats",
    "get_messages",
    "clear_queue"
  ]
  @call_ms 5_000
  @live ~w(starting live)
  @root_start_ms 30_000

  @doc false
  def manager_of(st, topic),
    do:
      Enum.find(
        Map.values(rows(st)),
        &(&1["topic"] == topic and &1["role"] in ["manager", "root"] and &1["status"] not in ["completed", "archived"])
      )

  # one look per tick at each Elixir-hosted topic's manager: no Session process (supervisor gave up,
  # node restart without adopt) or a session parked :errored counts as dead
  #
  # The info calls (up to 5 s each) run in a task, in parallel, so a slow manager never stalls the
  # runtime process (every command and message goes through it); the results come back as
  # {:root_looks, [{id, result}]} and are applied by apply_root_looks/2.
  @doc false
  def root_watch(st) do
    m = Runtime.mod(st)
    targets = Tick.targets(rows(st), @live)
    t = System.monotonic_time(:millisecond)
    # a probe task that died without answering must not block the watch for good: after 30 s look again
    if targets == [] or not Tick.due?(st.root_probing, t, 30_000) do
      st
    else
      me = self()

      Runtime.run(st, fn ->
        send(me, {:root_looks, Tick.looks(m, targets)})
      end)

      Map.put(st, :root_probing, t)
    end
  end

  @doc false
  def apply_root_looks(st, looks) do
    now = System.monotonic_time(:millisecond)

    for {id, look} <- looks,
        s = row(st, id),
        s["status"] in @live,
        is_binary(s["topic"]),
        reduce: Map.put(st, :root_probing, nil) do
      st ->
        case Tick.classify(look) do
          :errored -> st |> unslow(s) |> unhealthy(s) |> root_down(s, now) |> Stale.auto_relaunch(s, now, "errored")
          :slow -> st |> unhealthy(s) |> slow_look(s, now)
          :gone -> st |> unslow(s) |> unhealthy(s) |> root_down(s, now) |> Stale.auto_relaunch(s, now, "gone")
          :healthy -> st |> unslow(s) |> healthy(s, now) |> Map.update(:root_down, %{}, &Map.delete(&1, s["topic"]))
        end
    end
  end

  # A manager whose info call times out (5 s) is busy, not gone: with a thousand sessions on a loaded
  # host a live manager answers late. Only no process (:noproc / any other exit) is "gone". A manager
  # that stays unresponsive for :mgr_slow_looks looks in a row (default 10, 5 min at the 30 s tick)
  # is treated as hung and relaunched like an errored one.
  @doc false
  def slow_look(st, s, now) do
    topic = s["topic"]
    n = Map.get(st, :root_slow, %{}) |> Map.get(topic, 0) |> Kernel.+(1)
    st = Map.update(st, :root_slow, %{topic => n}, &Map.put(&1, topic, n))
    limit = st.o[:mgr_slow_looks] || 10

    case Tick.slow_verdict(n, limit) do
      :warn ->
        Logger.warning(
          "edge runtime: manager #{s["id"]} of #{topic} did not answer its info call (busy); not relaunching"
        )

        st

      :wait ->
        st

      :hung ->
        Logger.warning("edge runtime: manager #{s["id"]} of #{topic} unresponsive for #{n} looks")
        st |> root_down(s, now) |> Stale.auto_relaunch(s, now, "unresponsive")
    end
  end

  @doc false
  def unslow(st, s), do: Map.update(st, :root_slow, %{}, &Map.delete(&1, s["topic"]))

  # The relaunch counter forgives a topic only after its manager stayed well for :mgr_healthy_ms
  # (default 10 min), not after one good look: a manager that flaps well/bad every tick used to get an
  # endless supply of fresh relaunch budgets.
  @doc false
  def healthy(st, s, now) do
    topic = s["topic"]

    case Map.get(st, :mgr_relaunch, %{}) do
      %{^topic => a} ->
        since = a["ok_since"] || now

        if now - since >= (st.o[:mgr_healthy_ms] || 600_000),
          do: Map.update!(st, :mgr_relaunch, &Map.delete(&1, topic)),
          else: Map.update!(st, :mgr_relaunch, &Map.put(&1, topic, Map.put(a, "ok_since", since)))

      _ ->
        st
    end
  end

  @doc false
  def unhealthy(st, s) do
    topic = s["topic"]

    case Map.get(st, :mgr_relaunch, %{}) do
      %{^topic => %{"ok_since" => _} = a} ->
        Map.update!(st, :mgr_relaunch, &Map.put(&1, topic, Map.delete(a, "ok_since")))

      _ ->
        st
    end
  end

  # R11 (hub stale.py check, kind no_root): a topic whose root stays gone/errored for more than
  # :stale_after_ms (10 min) gets ONE muted topic.stale row per down episode; never an ask
  @doc false
  def root_down(st, s, now) do
    topic = s["topic"]
    down = Map.get(st, :root_down, %{})
    d = down[topic] || %{"at" => now, "iso" => DateTime.utc_now() |> DateTime.to_iso8601(), "sent" => false}
    after_ms = st.o[:stale_after_ms] || Polianka.Root.Stale.stale_after_ms()

    d =
      if not d["sent"] and now - d["at"] > after_ms do
        mins = max(1, div(now - d["at"], 60_000))
        text = "#{topic} has sessions but no root for #{mins} min"

        Runtime.publish(st, s, "topic.stale", %{
          "kind" => "no_root",
          "release" => nil,
          "live" => nil,
          "topic_name" => topic,
          "since" => d["iso"],
          "detail" => text,
          "key" => "no_root:" <> d["iso"],
          "older" => false,
          "takeaway" => text
        })

        Map.put(d, "sent", true)
      else
        d
      end

    Map.put(st, :root_down, Map.put(down, topic, d))
  end

  @doc false
  def ensure_root(st, %{"role" => r, "topic" => topic} = s) when r in ["manager", "root"] and is_binary(topic) do
    cond do
      is_pid(st.roots[topic]) and Process.alive?(st.roots[topic]) ->
        st

      Slow.running?(st, {:root, topic}) ->
        st

      true ->
        job = root_job(st, s)
        {_, st} = Slow.run_io(st, {:root, topic}, job, @root_start_ms, ctx: s["id"])
        st
    end
  end

  def ensure_root(st, _), do: st

  # the start of a topic's root: builds its options (audit_opt reads the repo) and starts it unlinked, off the
  # runtime when the flag is on. The runtime links the pid when the result arrives.
  @doc false
  def root_job(st, s) do
    topic = s["topic"]
    m = Runtime.mod(st)
    # MFA callbacks, not closures: the root outlives hot loads of this module
    deliver = {Polianka.Edge.Runtime.Roots, :root_deliver, [m]}
    sid = s["id"]
    # the root watches the manager session: a turn that ends idle confirms what it took, a crash re-sends
    watch = [
      subscribe: {Polianka.Edge.Runtime.Roots, :root_subscribe, [m]},
      idle: {Polianka.Edge.Runtime.Roots, :root_idle, [m, sid]}
    ]

    repo = host_repo(st, s)
    me = self()
    start = st.o[:root_start] || (&root_start_unlinked/1)
    root_dir = Path.join([st.root, "roots", topic])
    extra = st.o[:root_opts] || []
    inst = st.inst

    fn ->
      # stuck-proposal sweep (Root.Sweep, from the :sweep timer) and the tracked-code audit card (Root.AuditScan)
      obl = [
        proposals: %{
          read: {Polianka.Edge.Runtime.Roots, :root_rows, [topic]},
          emit: {Polianka.Edge.Runtime.Roots, :root_emit, []}
        },
        audit: audit_opt(repo, topic),
        # C32: post-turn watch nudge from the topic's intents and armed watches
        nudge: %{
          intents: {Polianka.Edge.Runtime.Roots, :root_rows_for, [topic, "intents"]},
          watches: {Polianka.Edge.Runtime.Roots, :root_rows_for, [topic, "watches"]},
          send: {Polianka.Edge.Runtime.Roots, :root_nudge, [m]}
        },
        # G45/C28: reviewer sessions settle through the runtime
        after_turn: {Polianka.Edge.Runtime.Roots, :root_after_turn, [me]}
      ]

      opts =
        [
          inst: inst,
          topic: topic,
          root_sid: sid,
          dir: root_dir,
          repo: repo,
          deliver: deliver,
          handler: Restarts.root_handler(me),
          emit: {Polianka.Edge.Runtime.Roots, :root_emit, []},
          extra: {Polianka.Edge.Runtime.Roots, :root_extra, [topic, repo]}
        ] ++ watch ++ obl ++ extra

      start.(opts)
    end
  end

  # the root is up (or is not): link it, then its hosts; whoever asked for the hosts meanwhile gets the answer
  @doc false
  def root_started(st, topic, sid, res) do
    st =
      case res do
        {:ok, pid} when is_pid(pid) ->
          Process.link(pid)
          st = %{st | roots: Map.put(st.roots, topic, pid)}
          if s = row(st, sid), do: ensure_hosts(st, s), else: st

        e ->
          Logger.warning("edge runtime: root #{topic} not started: #{inspect(e, limit: 5)}")
          st
      end

    st
  end

  # unlinked: a task that exits would take a linked parent's child with it; the runtime links the pid itself
  @doc false
  def root_start_unlinked(opts) do
    topic = opts[:topic]
    # the root is a (temporary) child of the topic's TopicSup, so it dies with that tree
    with true <- is_binary(topic) and is_atom(opts[:inst]) and opts[:inst] != nil,
         {:ok, _} = ok <- TopicEdge.start_child(opts[:inst], topic, Polianka.Root.Server.child_spec(opts)) do
      ok
    else
      _ -> GenServer.start(Polianka.Root.Server, opts, Keyword.take(opts, [:name]))
    end
  end

  @doc false
  def hosts_call(st, topic, from) do
    if Slow.running?(st, {:root, topic}),
      do: {:noreply, Slow.wait(st, {:root, topic}, from)},
      else: {:reply, st.hosts[topic], st}
  end

  @doc false
  def io_info({:io_done, key, res}, st), do: io_finish(st, key, res)
  def io_info({:io_boot}, st), do: Runtime.boot_children(st)

  def io_info({:io_deadline, key}, st) do
    {e, st} = Slow.expire(st, key)
    if e, do: io_finished(st, key, e, {:error, :timeout}), else: st
  end

  def io_info({:DOWN, ref, :process, pid, reason}, st) do
    case Slow.down(st, ref) do
      {key, e, st} -> io_finished(st, key, e, {:error, {:down, reason}})
      nil -> hosts_down(st, pid, reason)
    end
  end

  # a monitored hosts supervisor (under TopicSup) is gone: same as the linked exit
  @doc false
  def hosts_down(st, pid, reason) do
    case Enum.find(st.hosts, fn {_, p} -> p == pid end) do
      {topic, _} -> hosts_died(%{st | hosts: Map.delete(st.hosts, topic)}, topic, reason)
      nil -> st
    end
  end

  # a job reported (or failed, or timed out): finish it, answer whoever waited on the topic's hosts
  @doc false
  def io_finish(st, key, res) do
    {e, st} = Slow.take(st, key)
    io_finished(st, key, e, res)
  end

  @doc false
  def io_finished(st, {:root, topic} = key, e, res) do
    if e == nil do
      # a late result after the deadline: nobody waits for it, a root that did start must not be left running
      with {:ok, pid} when is_pid(pid) <- res, do: Process.exit(pid, :shutdown)
      Logger.warning("edge runtime: late result for #{inspect(key)} dropped")
      st
    else
      st = root_started(st, topic, e.ctx, res)
      Enum.each(e.waiters, &GenServer.reply(&1, st.hosts[topic]))
      st
    end
  end

  # a continuation job (io_then/6): its result goes to Restarts.io_cont/3; a late one (past the deadline) is dropped
  def io_finished(st, {:cont, _} = key, nil, _res) do
    Logger.warning("edge runtime: late result for #{inspect(key)} dropped")
    st
  end

  def io_finished(st, {:cont, _}, e, res), do: Restarts.io_cont(st, e.ctx, res)

  def io_finished(st, {:defer, _} = key, e, res), do: Defer.finished(st, key, e, res)

  def io_finished(st, _key, _e, _res), do: st

  @doc """
  Runs `fun` off the runtime and then `Restarts.io_cont(st, ctx, result)`
  on the runtime. One job per `key`: a second one while it runs is dropped (its continuation is already coming).
  """
  def io_then(st, _topic, key, fun, ms, ctx) do
    {_, st} = Slow.run_io(st, {:cont, key}, fun, ms, ctx: ctx)
    st
  end

  @doc false
  def root_deliver(m, sid, text, "steer"), do: m.request(sid, %{req: "soft_interrupt", content: text, urgent: false})
  def root_deliver(m, sid, text, "no_reply"), do: Runtime.custom_send(m, sid, text, false)
  def root_deliver(m, sid, text, _how), do: m.send_message(sid, text)

  @doc false
  def topic_root(st, topic),
    do: Enum.find(Map.values(rows(st)), &(&1["topic"] == topic and &1["role"] in ["manager", "root"]))

  @doc false
  def results_of(st, topic) do
    case st.o[:topic_rows] do
      f when is_function(f, 2) -> f.(topic, "results") || []
      _ -> topic_rows(topic, "results")
    end
  end

  @doc false
  def series_of(rows, %{"series" => se, "id" => id}) when is_binary(se) do
    case for(x <- rows, x["series"] == se and x["id"] != id, do: "#{x["id"]} [#{x["status"]}]") do
      [] -> nil
      l -> Enum.join(l, ", ")
    end
  end

  def series_of(_, _), do: nil

  # G45/C28 (TS resultsrt.ts onChildSettled): a reviewer's turn ended; read its report and apply Review.Reviewer's plan
  @doc false
  def review_settled(st, sid, outcome) do
    case row(st, sid) do
      %{"review" => %{}} = s ->
        # the report is read from the checkout (NFS), off the runtime
        job = fn -> read_report(host_repo(st, s) || "", s["name"] || sid) end
        io_then(st, s["topic"], {:review_settled, sid}, job, 30_000, {:review_settled, sid, outcome})

      _ ->
        st
    end
  end

  defp read_report(repo, name) do
    with {:ok, b} <- File.read(Path.join([repo, "dev", "sessions", name, "report.json"])),
         {:ok, m} <- JSON.decode(b) do
      m
    else
      _ -> nil
    end
  end

  @doc false
  def review_report(st, sid, outcome, res) do
    rep = if is_map(res), do: res

    with %{"review" => %{} = info} = s <- row(st, sid) do
      rec = %{
        "id" => sid,
        "name" => s["name"] || sid,
        "model" => s["model"],
        "thinking" => s["thinking"] || Effort.planned(s["model"])
      }

      case Reviewer.settled(info, rec, outcome, rep, RootText.iso(System.os_time(:millisecond))) do
        :ignore ->
          st

        {info2, actions} ->
          st = if info2, do: Runtime.update(st, sid, %{"review" => info2}), else: st
          Enum.reduce(actions, st, &review_action(&2, s, info, &1))
      end
    else
      _ -> st
    end
  end

  @doc false
  def review_action(st, s, info, act) do
    topic = s["topic"]

    res =
      Enum.find(results_of(st, topic), &(is_map(&1) and &1["id"] == info["result"])) ||
        %{"id" => info["result"], "node" => info["node"]}

    owner = %{"id" => res["node"] || info["node"], "topic" => topic}
    m = Runtime.mod(st)

    case act do
      {:nudge, text} ->
        Runtime.run(st, fn -> m.send_message(s["id"], text) end)
        st

      {:finish, state} ->
        r = Reviewer.finish(res, info["req"], state)

        Runtime.publish(st, owner, "result.updated", %{
          "result" => res["id"],
          "patch" => %{"review_requests" => r["review_requests"] || []}
        })

        st

      {:review, review} ->
        review = Map.put(review, "status_after", res["status"])

        Runtime.publish(st, owner, "result.reviewed", %{
          "result" => res["id"],
          "status" => res["status"],
          "review" => review,
          "takeaway" => "reviewer #{s["name"]}: #{review["verdict"]}"
        })

        st

      {:post, takeaway, md} ->
        root = topic_root(st, topic)
        by = if md, do: s, else: root || s

        post =
          reject_nil(%{
            "id" => "p_" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower),
            "node" => by["id"],
            "takeaway" => takeaway,
            "text" => md,
            "level" => "fyi",
            "links" => if(md, do: %{"result" => res["id"]}, else: %{}),
            "created_at" => RootText.iso(System.os_time(:millisecond)),
            "attachments" => []
          })

        Runtime.publish(st, by, "post.created", post)
        st

      {:root, text} ->
        if (root = topic_root(st, topic)) && live?(st, root["id"]),
          do: Runtime.run(st, fn -> m.send_message(root["id"], text) end)

        st

      {:kill, why} ->
        st
        |> Runtime.update(s["id"], %{"review" => nil})
        |> then(&elem(Commands.run("kill", %{"session" => s["id"], "reason" => why, "actor" => "system"}, &1), 1))

      _ ->
        st
    end
  end

  @doc false
  def root_after_turn(rt, sid, t), do: Polianka.Edge.Router.cast(rt, {:sid, sid}, {:review_settled, sid, t["outcome"]})

  @doc false
  def root_nudge(m, sid, text), do: m.send_message(sid, text)
  @doc false
  def root_rows_for(topic, table, _sid), do: topic_rows(topic, table)
  @doc false
  def root_subscribe(m, id), do: subscribe_session(m, id)
  @doc false
  def root_idle(m, sid), do: idle?(m, sid)

  # the topic's host libraries (actions, watches, jobs feeds) under their own per-topic
  # supervisor, linked like the root; a crash there never touches the root or sessions
  @doc false
  def ensure_hosts(st, %{"topic" => topic} = s) do
    if (is_pid(st.hosts[topic]) and Process.alive?(st.hosts[topic])) or st.o[:hosts] == false do
      st
    else
      repo = host_repo(st, s)

      opts =
        [inst: st.inst, topic: topic, root: st.root, repo: repo, dev_dir: host_dev_dir(repo, s), root_sid: s["id"]] ++
          (st.o[:host_opts] || [])

      case start_hosts(topic, opts) do
        {:ok, pid} ->
          rows = st.o[:watch_rows]
          Runtime.run(st, fn -> restore_watches(topic, rows) end)
          %{st | hosts: Map.put(st.hosts, topic, pid)}

        e ->
          Logger.warning("edge runtime: hosts #{topic} not started: #{inspect(e, limit: 5)}")
          st
      end
    end
  end

  # actions read the topic folder's .pi/hub.json: an adopted manager's cwd (the TS topic
  # folder) wins over the edge-wide repo
  @doc false
  def host_repo(st, s) do
    cwd = s["cwd"]
    if s["adopted"] == true and is_binary(cwd) and File.dir?(cwd), do: cwd, else: st.o[:repo]
  end

  # action logs go where TS puts them, <folder>/dev/topics/<topic dir>/actions, never into the
  # checkout's root (an untracked actions/ there trips the tracked-code audit): the adopted slug's
  # dir, else the only topic dir, else .pi/dev (runtime state, ignored)
  @doc false
  def host_dev_dir(nil, _s), do: nil

  def host_dev_dir(repo, s) do
    topics = Path.join([repo, "dev", "topics"])

    dirs =
      case File.ls(topics),
        do: (
          {:ok, l} -> Enum.filter(l, &File.dir?(Path.join(topics, &1)))
          _ -> []
        )

    # "pi_name": the slug field adopted managers had before it was renamed
    slug = s["slug"] || s["pi_name"]

    cond do
      is_binary(slug) and slug in dirs -> Path.join(topics, slug)
      length(dirs) == 1 -> Path.join(topics, hd(dirs))
      true -> Path.join([repo, ".pi", "dev"])
    end
  end

  # the hosts are a child of the topic's TopicSup (monitored, not linked); a command without a topic keeps them linked
  @doc false
  def start_hosts(topic, opts) do
    if is_atom(opts[:inst]) and opts[:inst] != nil do
      case TopicEdge.start_child(opts[:inst], topic, %{
             id: :hosts,
             start: {Hosts, :start_link, [opts]},
             type: :supervisor
           }) do
        {:ok, pid} ->
          Process.monitor(pid)
          {:ok, pid}

        e ->
          e
      end
    else
      Hosts.start_link(opts)
    end
  end

  # the per-topic budget (5 restarts / 60 s) is spent: retry a few times, slowly, then stay down
  @doc false
  def hosts_died(st, topic, reason) do
    n = Map.get(st.host_fails, topic, 0) + 1
    Logger.error("edge runtime: hosts for #{topic} down (#{n}): #{inspect(reason, limit: 5)}")
    if n <= 3, do: Process.send_after(self(), {:restart_hosts, topic}, st.o[:hosts_retry_ms] || 30_000)
    %{st | host_fails: Map.put(st.host_fails, topic, n)}
  end

  defp restore_rows(topic, hub, ws, gs, wk) do
    wk = Enum.filter(wk || [], &(&1["state"] in ["queued", "held"]))
    armed = Enum.count(ws || [], &(&1["state"] in ["armed", nil]))

    if hub && (ws != [] or gs != [] or wk != []) do
      r =
        try do
          Polianka.Watches.restore(hub, ws || [], gs || [], wk)
        catch
          k, e -> {:error, {k, e}}
        end

      c =
        try do
          Polianka.Watches.carryover(hub)
        catch
          _, _ -> nil
        end

      counts = if is_map(c), do: Map.take(c, [:started, :converted, :closed, :failed]), else: r

      Logger.info(
        "edge runtime: watches carried over for #{topic}: #{length(ws || [])} rows (#{armed} live), #{length(gs || [])} guards, #{length(wk)} wakes -> #{inspect(counts)}"
      )

      r
    end
  end

  @doc false
  def restore_watches(topic, rows, try_n \\ 1) do
    hub = Hosts.watches(topic)

    read =
      case rows do
        f when is_function(f, 1) ->
          with {:ok, w} <- fn_rows(f, "watches"),
               {:ok, g} <- fn_rows(f, "watch_guards"),
               {:ok, k} <- fn_rows(f, "watch_wakes"),
               do: {:ok, {w, g, k}}

        {w, g} ->
          {:ok, {w, g, []}}

        _ ->
          with {:ok, w} <- topic_rows_strict(topic, "watches"),
               {:ok, g} <- topic_rows_strict(topic, "watch_guards"),
               {:ok, k} <- topic_rows_strict(topic, "watch_wakes"),
               do: {:ok, {w, g, k}}
      end

    case read do
      {:ok, {ws, gs, wk}} ->
        restore_rows(topic, hub, ws, gs, wk)

      e ->
        # the topic is still replaying at boot: never give up silently, a watch that is not
        # restored never checks again
        if try_n < 40 do
          Logger.info("edge runtime: watches for #{topic} not read yet (#{inspect(e, limit: 3)}), retry #{try_n}")
          base = Polianka.Config.get(:watch_restore_retry_ms)
          Process.sleep(min(try_n * base, 15_000))
          restore_watches(topic, rows, try_n + 1)
        else
          Logger.warning("edge runtime: watches for #{topic} never restored: #{inspect(e, limit: 3)}")
          e
        end
    end
  end

  @doc false
  def fn_rows(f, kind) do
    case f.(kind) do
      l when is_list(l) -> {:ok, l}
      {:ok, l} when is_list(l) -> {:ok, l}
      nil -> {:ok, []}
      e -> {:error, e}
    end
  end

  @doc false
  # core in this node: read the topic directly, else over the edge link (Polianka.Locality)
  def topic_rows_strict(topic, kind), do: Polianka.Locality.topic_rows(topic, kind)

  # the audit runs only on a checkout that is its own git repo: a folder inside a bigger repo (the home
  # dir is one here) would report the whole outer repo's changes as outside every session's access
  @doc false
  def audit_opt(repo, topic) do
    if is_binary(repo) and File.exists?(Path.join(repo, ".git")),
      do: %{
        repo: repo,
        sessions: {Polianka.Edge.Runtime.Roots, :root_access, [topic, repo]},
        emit: {Polianka.Edge.Runtime.Roots, :root_emit, []}
      },
      else: nil
  end

  # Root.Server callbacks (run in its tasks, never in its loop)
  @doc false
  # G32 (TS deliverAnswer): extra text for Lili's answer to a guard card. :audit "worktree" moves
  # the saved patch onto a new worktree branch (the checkout revert is the topic server's audit task);
  # :pre_approval mints a one-use grant for exactly that action (05 §6.7). nil = nothing to add.
  def root_extra(topic, repo, kind, ask, ans)

  def root_extra(_topic, repo, :audit, ask, %{"option" => "worktree"}) when is_binary(repo) do
    a = Polianka.Root.Audit.audit(ask) || %{}
    mover = Polianka.Config.get(:test_audit_mover) || (&audit_move/3)

    case mover.(repo, a["patch"], List.first(List.wrap(a["suspects"]))) do
      {:ok, name} ->
        name

      e ->
        Logger.warning("edge runtime: audit move to worktree: #{inspect(e, limit: 5)}")
        nil
    end
  end

  def root_extra(topic, _repo, :pre_approval, ask, ans) do
    opt = ans["option"]
    act = ask["action"]

    if is_map(act) and opt in [nil, "approve", "yes", "edit"] do
      cls = to_string(ask["irreversible_class"])
      input = act["input"] || %{}
      pat = input["command"] || input["cmd"] || JSON.encode!(input)
      now = System.system_time(:millisecond)

      attrs = %{
        "cls" => cls,
        "class" => cls,
        "pattern" => pat,
        "scope" => %{"class" => cls, "pattern" => pat},
        "when" => "session",
        "session" => ask["session"],
        "topic" => topic,
        "ask" => ask["id"],
        "by" => ans["by"] || ans["actor"] || "human",
        "max_uses" => 1,
        "uses_left" => 1,
        "via" => "card",
        "note" => "pre-approval: #{cls} #{String.slice(to_string(pat), 0, 120)}",
        "expires_at" => (now + 2 * 3_600_000) |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()
      }

      grant = Polianka.Config.get(:test_pre_approval_grant)

      case grant.(attrs) do
        {:error, _} = e ->
          Logger.warning("edge runtime: pre-approval grant: #{inspect(e)}")
          nil

        _ ->
          "Pre-approved: run exactly that command now."
      end
    end
  end

  def root_extra(_topic, _repo, _kind, _ask, _ans), do: nil

  @doc false
  # a new worktree branch from HEAD with the saved audit patch applied and committed
  def audit_move(repo, patch_rel, _owner) do
    name = "audit-" <> Calendar.strftime(DateTime.utc_now(), "%Y%m%d%H%M%S")
    dest = Path.join([repo, "dev", "worktrees", name])

    with {:ok, info} <- spawned(Polianka.Worktrees.spawn(repo, dest, name, base: "HEAD"), repo) do
      patch = is_binary(patch_rel) && Path.expand(patch_rel, repo)

      if patch && File.regular?(patch) do
        case Polianka.Worktrees.Git.run(info.path, ["apply", "--whitespace=nowarn", patch], timeout: 20_000) do
          {:ok, _} -> Polianka.Worktrees.commit(repo, info.path, "Move uncommitted changes out of the checkout")
          e -> Logger.warning("edge runtime: audit move: git apply failed: #{inspect(e, limit: 5)}")
        end
      end

      {:ok, name}
    end
  end

  @doc false
  def spawned({:pending, h}, repo), do: Polianka.Worktrees.await(repo, h)
  def spawned(r, _), do: r

  @doc false
  def root_rows(topic, table), do: topic_rows(topic, table)

  @doc false
  def root_emit(type, node, payload), do: Polianka.Edge.Runtime.HostDeps.emit(type, node, payload, nil)

  @doc false
  # the topic's live sessions with what they may write, as repo-relative globs (Root.AuditScan)
  def root_access(topic, repo) do
    live =
      for {sid, s} <- Runtime.sessions(), s["topic"] == topic do
        %{"id" => sid, "name" => s["name"] || sid, "roots" => BrokerGlue.writable_roots(sid)}
      end

    # sessions that already ended (done, stopped) drop out of the live registry before the
    # async scan runs: their granted access still counts, from the topic's projected rows
    rows =
      for r <- topic_rows(topic, "sessions"), is_binary(r["id"]) do
        %{
          "id" => r["id"],
          "name" => r["name"] || r["id"],
          "roots" => Polianka.Access.writable(Polianka.Access.of_row(r))
        }
      end

    Polianka.Root.AuditScan.writers(live ++ rows, repo)
  catch
    _, _ -> []
  end

  @doc false
  def topic_rows(topic, kind) do
    case Polianka.Locality.topic_rows(topic, kind) do
      {:ok, rows} -> rows
      _ -> []
    end
  end

  # a session (re)attached: its jobs feed, and any watch wakes held for it
  @doc false
  def attached(st, s) do
    topic = s["topic"]
    m = Runtime.mod(st)
    o = st.o

    Runtime.run(st, fn ->
      if feeds = Hosts.feeds(topic),
        do: DynamicSupervisor.start_child(feeds, {JobsFeed, [sid: s["id"], session: m] ++ (o[:jobs_opts] || [])})

      if hub = Hosts.watches(topic), do: Polianka.Watches.owner_resumed(hub, s["id"])
    end)
  end

  @doc false
  def live?(st, sid), do: match?(%{"status" => s} when s in @live, row(st, sid))

  @doc false
  def reg_sid(sid) do
    Registry.register(Polianka.Registry, {:edge_rt_sid, sid}, nil)
  rescue
    _ -> :ok
  end

  @doc false
  def subscribe_session(m, id) do
    if Code.ensure_loaded?(m) and function_exported?(m, :subscribe, 1) do
      with :ok <- m.subscribe(id), pid when is_pid(pid) <- whereis_session(m, id), do: {:ok, pid}
    end
  end

  @doc false
  def whereis_session(m, id),
    do:
      if(function_exported?(m, :whereis, 1),
        do: m.whereis(id),
        else: GenServer.whereis(Polianka.Session.Server.via(id))
      )

  @doc "The topic root server for `topic` on this edge, or nil."
  def root(server \\ Runtime, topic) do
    case TopicEdge.whereis(server, topic) do
      nil -> nil
      pid -> GenServer.call(pid, {:root, topic}, @call_ms)
    end
  end

  @doc false
  def idle?(m, id), do: match?(%{status: :idle}, Answers.safe_info(m, id))

  # ------------------------------------------------------------ rpc

  # the rpc a command carries when it needs jcode's answer (not fire and forget), else nil
  @doc false
  def sync_rpc(%{"op" => op} = c) when op in ["rpc", "send"] do
    r = c["rpc"] || get_in(c, ["args", "rpc"]) || c["args"] || c
    if is_map(r) and r["type"] in @sync_types, do: r
  end

  def sync_rpc(%{"op" => op} = c) when op in ["set_model", "set_thinking_level"],
    do: Map.merge(c["args"] || %{}, Map.take(c, ~w(provider modelId model level))) |> Map.put("type", op)

  def sync_rpc(_), do: nil
end
