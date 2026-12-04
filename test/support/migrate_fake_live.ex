defmodule Polianka.Migrate.FakeLive do
  @moduledoc "Test double for `Polianka.Migrate.Live`: topics, sessions and head seqs live in a named Agent."
  @behaviour Polianka.Migrate.Live
  alias Polianka.Topic.Owner

  @name __MODULE__

  @doc """
  Start the double. `topics` is `%{id => opts}` with `head:` (default 10), `sessions:` (rows, default none),
  `stuck:` (a close stops nothing) and `growing:` (every head read moves the head). `outbox:` pending edge events.
  """
  def start(topics, opts \\ []) do
    state = %{
      topics:
        Map.new(topics, fn {t, o} ->
          {t, Map.merge(%{head: 10, sessions: [], runs: [], stuck: false, growing: false}, Map.new(o))}
        end),
      outbox: opts[:outbox] || 0,
      attached: MapSet.new(opts[:attached] || []),
      runtime_db: opts[:runtime_db],
      calls: []
    }

    {:ok, _} = Agent.start_link(fn -> state end, name: @name)
    :ok
  end

  def stop, do: if(Process.whereis(@name), do: Agent.stop(@name), else: :ok)
  def calls, do: Agent.get(@name, &Enum.reverse(&1.calls))
  def update(fun), do: Agent.update(@name, fun)

  @impl true
  def topics, do: Agent.get(@name, &(&1.topics |> Map.keys() |> Enum.sort()))

  @impl true
  def sessions(topic), do: Agent.get(@name, &get_in(&1, [:topics, topic, :sessions]))

  @impl true
  def run_dirs(topic), do: Agent.get(@name, &get_in(&1, [:topics, topic, :runs]))

  @impl true
  def attached?(topic), do: Agent.get(@name, &MapSet.member?(&1.attached, topic))

  @impl true
  def close(topic) do
    Agent.update(@name, fn st ->
      st = %{st | calls: [{:close, topic, Owner.window() != nil} | st.calls]}
      t = st.topics[topic]
      stopped = if t.stuck, do: t.sessions, else: Enum.map(t.sessions, &Map.put(&1, "status", "stopped"))
      put_in(st, [:topics, topic, :sessions], stopped)
    end)
  end

  @impl true
  def attach_refused?(topic), do: not Owner.local?(topic)

  @impl true
  def head_seq(topic) do
    Agent.get_and_update(@name, fn st ->
      t = st.topics[topic]
      head = t.head
      {head, if(t.growing, do: put_in(st, [:topics, topic, :head], head + 1), else: st)}
    end)
  end

  @impl true
  def outbox_pending, do: Agent.get(@name, & &1.outbox)

  @impl true
  def topic_meta(topic), do: %{"slug" => topic, "cwd" => "/work/" <> topic}

  @impl true
  def restore_rows(topic, rows) do
    Agent.update(@name, &%{&1 | calls: [{:restore_rows, topic, rows} | &1.calls]})

    with path when is_binary(path) <- Agent.get(@name, & &1.runtime_db) do
      db = Polianka.EdgeStore.open(path)
      pairs = for r <- rows.sessions, do: {"s:" <> r["id"], r}
      :ok = Polianka.EdgeStore.kv_put_many(db, pairs ++ rows.pairs)
      for {id, body} <- rows.applied, do: Polianka.EdgeStore.applied_put(db, id, body)
      Polianka.EdgeStore.close(db)
    end

    :ok
  end

  @impl true
  def runtime_snapshot(dest) do
    case Agent.get(@name, & &1.runtime_db) do
      nil -> dest |> Polianka.EdgeStore.open() |> Polianka.EdgeStore.close()
      src -> File.cp(src, dest)
    end
  end

  @flag {Polianka.Flags, :strict_no_autostart}

  @doc "Turn strict_no_autostart on for `topics` (erase with `unflag/0`)."
  def flag(topics), do: :persistent_term.put(@flag, %{default: false, topics: MapSet.new(topics)})
  def unflag, do: :persistent_term.erase(@flag)

  @doc """
  Preflight options that make every check pass under `dir`: a data dir with a core.db, a pinned release (shared flock
  held by the caller), a pjcode that says version 2, a fresh backup, an empty presence dir, plenty of free space.
  """
  def preflight_opts(dir) do
    data = Path.join(dir, "data")
    rel = Path.join(dir, "release")
    backups = Path.join(dir, "bk/backups")
    File.mkdir_p!(data)
    File.mkdir_p!(backups)
    File.mkdir_p!(Path.join(dir, "presence"))
    File.write!(Path.join(data, "core.db"), "x")
    File.write!(Path.join(backups, "core-202601010000.db.zst"), "x")
    {:ok, _lock} = Polianka.TopicNode.Flock.take(Path.join(rel, ".in-use"), mode: :shared)
    pj = Path.join(dir, "pjcode")
    File.write!(pj, "#!/bin/sh\necho pjcode 2\n")
    File.chmod!(pj, 0o755)

    topics = Path.join(dir, "topics")
    File.mkdir_p!(topics)
    nb = Path.join(dir, "polianka-node")
    File.write!(nb, "#!/bin/sh\nexit 0\n")
    File.chmod!(nb, 0o755)
    jhome = Path.join(dir, "jhome")
    File.mkdir_p!(jhome)

    File.write!(
      Path.join(topics, "node.env"),
      "POLIANKA_HUB_URL=ws://127.0.0.1:1/ws/topic\nPOLIANKA_HUB_TOKEN=tok\nPOLIANKA_NODE_HOST=testhost\n" <>
        "POLIANKA_JCODE_HOME=#{jhome}\nPOLIANKA_JCODE_BIN=#{nb}\n"
    )

    [
      node_bin: nb,
      jobs_fun: fn _ -> [] end,
      host: "testhost",
      find_fun: fn _ -> "/usr/bin/true" end,
      hub_fun: fn -> %{enabled: true, hub: true} end,
      token_ok_fun: fn _, _ -> {:ok, "testhost"} end,
      data_dir: data,
      topics_dir: topics,
      release_dir: rel,
      backup_dir: backups,
      presence_dir: Path.join(dir, "presence"),
      pjcode: pj,
      free_fun: fn _ -> 10_000_000_000 end,
      procs_fun: fn _ -> [] end
    ]
  end

  @doc "Child spec and name of a throwaway hub store under `dir`."
  def store(dir) do
    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    name = :"mig_store_#{System.unique_integer([:positive])}"

    spec =
      Supervisor.child_spec(
        {Polianka.EventStore,
         path: Path.join(dir, "core.db"), name: name, segment_ms: :off, disk_ms: :off, backup_hour: :off},
        id: name
      )

    {spec, name}
  end

  @doc """
  A small hub for the data-plane tests: events for topics `a` (3) and `b` (2) in `store`, a `_cmd:e1` slice with one
  applied and one pending command per topic, and a runtime.db under `dir` with the session rows of both topics, a
  policy row, settings of `a` and one applied command. Returns `%{heads: %{"a" => 3, "b" => 2}, runtime_db: path}`.
  """
  def hub_fixture(dir, store) do
    for {t, n} <- [{"a", 3}, {"b", 2}], i <- 1..n do
      ev = %{"id" => "#{t}-#{i}", "type" => "post.created", "node" => "n1", "payload" => %{"id" => "p#{t}#{i}"}}
      {:ok, _} = Polianka.EventStore.append(store, t, [ev])
    end

    for {id, t} <- [{"c-pending-a", "a"}, {"c-pending-b", "b"}] do
      rec = %{
        "edge" => "e1",
        "id" => id,
        "cmd" => %{"op" => "x", "topic" => t},
        "created_ms" => 10,
        "expires_at" => 9_999_999_999_999,
        "status" => "pending"
      }

      {:ok, _} = Polianka.EdgeLink.CmdLog.create(store, rec)
    end

    rt = Path.join(dir, "live-runtime.db")
    db = Polianka.EdgeStore.open(rt)

    :ok =
      Polianka.EdgeStore.kv_put_many(db, [
        {"s:m1", %{"topic" => "a", "role" => "manager", "cwd" => "/work/a"}},
        {"s:w1", %{"topic" => "a", "role" => "worker"}},
        {"s:m2", %{"topic" => "b", "role" => "manager", "cwd" => "/work/b"}},
        {"session_index", ["m1", "w1", "m2"]},
        {"policy", %{"p" => 1}},
        {"topic_settings:a", %{"x" => 1}}
      ])

    :ok = Polianka.EdgeStore.applied_put(db, "ap1", %{"topic" => "a", "status" => "ok"})
    Polianka.EdgeStore.close(db)
    %{heads: %{"a" => 3, "b" => 2}, runtime_db: rt}
  end
end
