defmodule Polianka.CLI.Open do
  @moduledoc """
  `polianka topic open [slug]` (and `bin/pjcode <slug>`, alias `bin/polianka-jcode`): the TS-free replacement of
  `polianka-jcode` (TS ext/host/jcode-root.ts `elixirHosted`). Runs on the edge node via
  `bin/polianka` → `Polianka.CLI.rpc`, so no dist cookie ever reaches a session.

  1. Find the topic of the caller's folder: a manager in `Edge.Runtime.sessions/0` whose `cwd`
     is the folder (and whose slug/name/topic matches `slug` when given).
  2. Ensure the manager is live (runtime `resume`, waits for the start) and read its
     home/run/jsid from `Session.Server.info/1` (the spec as fallback).
  3. Reply `exec` with the TUI argv exactly as elixirHosted spawns it:
     `env JCODE_HOME=<home> POLIANKA_JCODE_MANAGER_TOPIC=<slug> JCODE_EXTERNAL_SERVER=1
      <jcode> --no-update --socket <run>/jcode.sock --resume <jsid>`.

  No topic here and a slug given: a native topic is created (`Polianka.Topic.create/2`, its
  manager spawned on this edge with `cwd` = the folder and `slug`), then opened.

  The backend is a module (`opts[:api]`, default this module) with `sessions() :: [map]`,
  `handle(cmd) :: map`, `info(sid) :: map | nil`, `create(name, kw) :: {:ok, %{topic, manager}}`.
  """

  alias Polianka.Edge.Runtime
  alias Polianka.TopicLink.Owner

  @live ~w(starting working idle waiting blocked running waiting_ask)
  # a manager in one of these is over: an open answers so, it never resumes or re-creates the topic
  @finished ~w(complete killed dead released)
  # how long a name lookup waits for a topic's tables (a restore at boot) before it answers busy
  @name_wait_ms 5_000
  @slug ~r/^[a-z0-9][a-z0-9-]{0,39}$/
  # `close` and `attach` also take the topic id: the TUI's env carries it when the topic has no valid slug
  @topic_id ~r/^t_[0-9A-Za-z]{4,40}$/

  # ------------------------------------------------------------ default backend

  # A core-only hub hosts no session (every topic runs on its topic node) and has no Edge.Runtime: it holds no
  # manager, so `topic list` is empty and `topic owner` answers from the node registry (none or topic_node).
  def sessions, do: if(edgeless?(), do: [], else: Runtime.sessions() |> Map.values())

  @doc "True on a node whose roles run no edge (the core-only hub): it has no Edge.Runtime to ask."
  def edgeless?(roles \\ Polianka.Config.get(:roles) || []),
    do: "core" in roles and "edge" not in roles and "topic" not in roles

  def handle(cmd), do: Runtime.handle(cmd)

  def info(sid) do
    Polianka.Session.Server.info(sid)
  catch
    :exit, _ -> nil
  end

  @doc """
  Create a topic whose manager runs on `kw[:host]`. On an edge-only node (a host node, step 7b) the topic
  is created by core over the edge link (`_topic_create`, core uses the link's authenticated edge as host),
  elsewhere in this node. `kw[:client]` overrides the link client (tests).
  """
  def create(name, kw) do
    {client, kw} = Keyword.pop(kw, :client, Polianka.EdgeLink.Client)
    roles = Polianka.Config.get(:roles) || []

    if "edge" in roles and "core" not in roles,
      do: create_remote(name, kw, client),
      else: Polianka.Topic.create(name, kw)
  end

  @doc "`create/2` over the edge link: `{:ok, %{topic, manager}}` or `{:error, msg}`."
  def create_remote(name, kw, client \\ Polianka.EdgeLink.Client) do
    f = %{
      "t" => "tool_req",
      "req_id" => "create-" <> Polianka.EdgeLink.Ulid.generate(),
      "tool" => "_topic_create",
      "args" => %{"name" => name, "cwd" => kw[:cwd], "slug" => kw[:slug]}
    }

    case Polianka.EdgeLink.Client.tool_req(client, f, 30_000) do
      {:ok, %{"ok" => true, "details" => %{"topic" => t, "manager" => m}}} when is_binary(t) ->
        {:ok, %{topic: t, manager: m}}

      {:ok, %{} = res} ->
        {:error, "core: " <> to_string(res["text"] || "topic create failed")}

      {:error, e} ->
        {:error, "core unreachable (#{inspect(e)})"}
    end
  catch
    :exit, r -> {:error, "core unreachable (#{inspect(r, limit: 5)})"}
  end

  @doc "The topic's human name (its `topics` row), nil when unknown: what pjcode and the TUI show, never the id."
  def topic_name(tid) when is_binary(tid) do
    case Polianka.Topic.rows(tid, "topics", 2_000) do
      {:ok, l} when is_list(l) ->
        Enum.find_value(l, &(&1["id"] == tid && is_binary(&1["name"]) && &1["name"] != "" && &1["name"]))

      _ ->
        nil
    end
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  def topic_name(_), do: nil

  @doc """
  The topic's name for matching an open (quint/topic_open.qnt, NAME_WAIT):
  `{:ok, name}`, `:none` (no name, or the topic is not held here) or `:busy` (its tables are still loading or its
  server did not answer within `wait_ms`). A busy answer must never be read as "no such topic".
  """
  def name_state(tid, wait_ms \\ @name_wait_ms)

  def name_state(tid, wait_ms) when is_binary(tid) do
    case Polianka.Topic.rows(tid, "topics", wait_ms) do
      {:ok, l} when is_list(l) ->
        case Enum.find_value(l, &(&1["id"] == tid && is_binary(&1["name"]) && &1["name"] != "" && &1["name"])) do
          nil -> :none
          n -> {:ok, n}
        end

      {:error, :no_topic} ->
        :none

      _ ->
        :busy
    end
  catch
    :exit, _ -> :busy
  end

  def name_state(_, _), do: :none

  # ------------------------------------------------------------ open

  @doc """
  Returns `{:ok, %{slug, topic, manager, home, run, jsid, created}}` or `{:error, msg}`.
  Options: `:api`, `:state_dir`, `:host` (edge for a new topic), `:wait_ms` (jsid wait, 60 s).
  """
  def resolve(slug, cwd, opts \\ []) do
    api = opts[:api] || __MODULE__

    cond do
      not is_binary(cwd) or cwd == "" ->
        {:error, "no working directory"}

      slug != nil and not Regex.match?(@slug, slug) ->
        {:error, "bad topic slug #{inspect(slug)} (want [a-z0-9][a-z0-9-]{0,39})"}

      true ->
        found(find(api, slug, cwd), api, slug, cwd, opts)
    end
  end

  defp found({:ok, mgr}, api, slug, _cwd, opts), do: live(api, mgr, slug, false, opts)
  defp found({:error, _} = e, _api, _slug, _cwd, _opts), do: e
  defp found({:retry, _} = r, _api, _slug, _cwd, _opts), do: r
  defp found({:moved, row}, _api, _slug, _cwd, _opts), do: {:error, Owner.moved_text(row)}

  defp found(:none, _api, nil, cwd, _opts),
    do: {:error, "no topic in #{cwd}; run `polianka topic open <slug>` here to create one"}

  defp found(:none, api, slug, cwd, opts) do
    if api == __MODULE__ and edgeless?(),
      do: {:error, "no edge here to create #{slug} on"},
      else: create_open(api, slug, cwd, opts)
  end

  @doc "The `exec` argv attaching the jcode TUI (elixirHosted)."
  def argv(%{home: home, run: run, jsid: jsid} = r, env \\ %{}) do
    bin = channel_bin(env["JCODE_BIN"] || env["POLIANKA_JCODE_BIN"] || env["PE_JCODE_BIN"] || "jcode")

    [
      "env",
      "JCODE_HOME=" <> home,
      "POLIANKA_JCODE_MANAGER_TOPIC=" <> tui_handle(r),
      "POLIANKA_TOPIC_NAME=" <> (r[:name] || r[:slug] || r[:topic]),
      "JCODE_SESSION_LABEL=" <> (r[:name] || r[:slug] || r[:topic]),
      "JCODE_EXTERNAL_SERVER=1",
      bin,
      "--no-update",
      "--socket",
      Path.join(run, "jcode.sock"),
      "--resume",
      jsid
    ]
  end

  # the slug when it is a valid one, else the topic id: polianka-leave closes the topic by this value
  defp tui_handle(r) do
    if is_binary(r[:slug]) and Regex.match?(@slug, r[:slug]), do: r[:slug], else: r[:topic] || r[:slug]
  end

  defp handle?(v), do: Regex.match?(@slug, v) or Regex.match?(@topic_id, v)

  @doc """
  CLI verb `polianka topic owner [slug]` (bin/pjcode, step 7b): read-only, `{:print, "live"}` when this node's
  runtime holds a non-finished manager/root for the folder (same match as `open`; several topics also count),
  else `{:print, "none"}`. Never creates or resumes anything. `{:error, msg}` on bad input or a busy edge.
  """
  def owner(slug, cwd, opts \\ []) do
    api = opts[:api] || __MODULE__

    cond do
      not is_binary(cwd) or cwd == "" ->
        {:error, "polianka: no working directory"}

      slug != nil and not handle?(slug) ->
        {:error, "polianka: bad topic slug #{inspect(slug)}"}

      true ->
        case find(api, slug, cwd) do
          :none -> {:print, "none"}
          {:retry, msg} -> {:error, "polianka: " <> msg}
          {:moved, r} -> {:print, "topic_node\t#{r["topic"]}\t#{r["home"]}"}
          _ -> {:print, "live"}
        end
    end
  rescue
    e -> {:error, "polianka: " <> Exception.message(e)}
  catch
    :exit, r -> {:error, "polianka: edge busy or down (#{inspect(r, limit: 5)})"}
  end

  @doc """
  CLI verb `polianka topic close [slug]` (pjcode close, and the watcher behind a quit TUI): close the folder's topic
  now. Every live session of the topic, children and manager, stops at once (a running turn is interrupted, its
  queued messages are kept) and its processes are killed; the sessions are resumed on the current jcode build when
  the manager is opened again. Returns `{:print, text}` or `{:error, msg}`.
  """
  def close(slug, cwd, opts \\ []) do
    api = opts[:api] || __MODULE__

    cond do
      not is_binary(cwd) or cwd == "" ->
        {:error, "polianka: no working directory"}

      slug != nil and not handle?(slug) ->
        {:error, "polianka: bad topic slug #{inspect(slug)}"}

      true ->
        case find(api, slug, cwd) do
          {:ok, %{"topic" => topic} = mgr} when is_binary(topic) -> close_topic(api, slug, topic, mgr)
          {:moved, row} -> {:error, "polianka: " <> Owner.moved_text(row)}
          {:error, _} = e -> e
          {:retry, msg} -> {:error, "polianka: " <> msg}
          _ -> {:error, "polianka: no topic in #{cwd} to close"}
        end
    end
  rescue
    e -> {:error, "polianka: " <> Exception.message(e)}
  catch
    :exit, r -> {:error, "polianka: edge busy or down (#{inspect(r, limit: 5)})"}
  end

  @doc """
  CLI verb `topic attach [slug] [pid]`: the topic's jcode renews its root lease (the TUI heartbeat, every 5 s from
  bin/polianka-leave). A topic's sessions start only while the lease is held. Returns `{:print, text}` or `{:error, msg}`.
  """
  def attach(slug, cwd, pid \\ nil, opts \\ []) do
    api = opts[:api] || __MODULE__

    cond do
      not is_binary(cwd) or cwd == "" ->
        {:error, "polianka: no working directory"}

      slug != nil and not handle?(slug) ->
        {:error, "polianka: bad topic slug #{inspect(slug)}"}

      true ->
        attached(find(api, slug, cwd), api, slug, cwd, pid)
    end
  rescue
    e -> {:error, "polianka: " <> Exception.message(e)}
  catch
    :exit, r -> {:error, "polianka: edge busy or down (#{inspect(r, limit: 5)})"}
  end

  defp attached({:ok, %{"topic" => topic} = mgr}, api, slug, _cwd, pid) when is_binary(topic) do
    case attach_op(api, mgr, pid) do
      :ok -> {:print, "attached topic #{slug || topic}"}
      {:error, _} = e -> e
    end
  end

  defp attached({:moved, row}, _api, _slug, _cwd, _pid), do: {:error, "polianka: " <> Owner.moved_text(row)}
  defp attached({:error, _} = e, _api, _slug, _cwd, _pid), do: e
  defp attached({:retry, msg}, _api, _slug, _cwd, _pid), do: {:error, "polianka: " <> msg}
  defp attached(_, _api, _slug, cwd, _pid), do: {:error, "polianka: no topic in #{cwd} to attach"}

  # the root lease of the topic: held while its jcode is attached; a manager, child or boot starts only under it
  defp attach_op(api, mgr, pid) do
    topic = mgr["topic"]

    c = %{
      "op" => "topic_attach",
      "topic" => topic,
      "args" => %{"topic" => topic, "pid" => pid},
      "actor" => "lili",
      "via" => "cli"
    }

    case api.handle(c) do
      %{"accepted" => false} = r -> {:error, "could not attach topic: #{r["error"]}"}
      _ -> :ok
    end
  end

  defp close_topic(api, slug, topic, mgr) do
    # now: the TUI has quit, so nothing waits: turns are interrupted and every process of the topic is killed
    c = %{
      "op" => "close_topic",
      "topic" => topic,
      "now" => true,
      "args" => %{"topic" => topic, "now" => true},
      "actor" => "lili",
      "via" => "cli"
    }

    case api.handle(c) do
      %{"accepted" => false} = r ->
        {:error, "polianka: could not close topic: #{r["error"]}"}

      %{"closed" => [_ | _] = q} = r ->
        left = if r["left_procs"] in [nil, 0], do: "", else: "; #{r["left_procs"]} process(es) still running"

        {:print,
         "closed topic #{slug || display(api, mgr)}: #{length(q)} session(s) stopped#{left}; open it again to resume them on the current jcode build"}

      %{"queued" => [_ | _] = q} ->
        {:print,
         "closing topic #{slug || display(api, mgr)}: #{length(q)} session(s) stop when their turn ends; open it again to resume them on the current jcode build"}

      _ ->
        {:print, "topic #{slug || display(api, mgr)} has no live session"}
    end
  end

  @doc "CLI verb: `{:exec, argv}`, `{:retry, msg}` (busy or loading: ask again shortly) or `{:error, msg}`."
  def run(slug, cwd, env \\ %{}, opts \\ []) do
    case resolve(slug, cwd, opts) do
      {:ok, r} ->
        {:exec, argv(r, env)}

      {:retry, msg} ->
        {:retry, "polianka: " <> msg}

      {:error, msg} ->
        {:error, "polianka: " <> msg}
    end
  rescue
    e -> {:error, "polianka: " <> Exception.message(e)}
  catch
    :exit, r -> {:error, "polianka: edge busy or down (#{inspect(r, limit: 5)})"}
  end

  @doc "jcode-root's jcodeChannelBin: a versioned `…/builds/versions/<v>/jcode` maps to `…/builds/current/jcode` when present."
  def channel_bin(bin, exists \\ &File.exists?/1) do
    case Regex.run(~r{^(.*/builds)/versions/[^/]+/(jcode(?:\.exe)?)$}, bin) do
      [_, b, j] -> if exists.(Path.join([b, "current", j])), do: Path.join([b, "current", j]), else: bin
      _ -> bin
    end
  end

  # ------------------------------------------------------------ list

  @doc """
  The topics of a folder for pjcode's picker (like jcode's bare `/topic`): Elixir managers whose
  `cwd` is the folder, except topics moved to a topic node (pjcode reads those from the node registry).
  Newest first: `[%{slug, topic, status, updated, host}]`.
  """
  def list(cwd, opts \\ []) do
    api = opts[:api] || __MODULE__

    mgrs =
      for s <- api.sessions(),
          s["role"] in ["manager", "root"],
          same_dir?(s["cwd"], cwd),
          s["status"] not in ["complete", "killed", "dead", "released"],
          # a moved topic's paused manager row stays here: pjcode lists that topic from the node registry (index.json)
          not match?({:moved, _}, moved_mgr(api, s)),
          do: s

    elixir =
      for m <- mgrs do
        %{
          slug: display(api, m),
          topic: m["topic"],
          status: m["status"] || "",
          updated: to_string(m["updated_at"] || m["started_at"] || ""),
          host: "elixir"
        }
      end

    elixir |> Enum.uniq_by(& &1.slug) |> Enum.sort_by(&{&1.updated, &1.slug}, :desc)
  end

  @doc "CLI verb `topic list`: one tab-separated line per topic (slug, host, status, updated)."
  def list_text(cwd, opts \\ []) do
    {:print, Enum.map_join(list(cwd, opts), "\n", &Enum.join([&1.slug, &1.host, &1.status, &1.updated], "\t"))}
  rescue
    e -> {:error, "polianka: " <> Exception.message(e)}
  catch
    :exit, r -> {:error, "polianka: edge busy or down (#{inspect(r, limit: 5)})"}
  end

  # ------------------------------------------------------------ find

  # a moved topic folder leaves a symlink at its old path (`Polianka.Topic.Move`): the manager's recorded cwd is the
  # old path, the caller stands in the new one
  defp same_dir?(a, b) when is_binary(a) and is_binary(b),
    do: a == b or Polianka.GitLock.realpath(a) == Polianka.GitLock.realpath(b)

  defp same_dir?(_, _), do: false

  # topic_open.qnt OWN_TOPIC: a topic node holds one topic, and the launcher routed this open to it by the
  # registry; it resolves its own id, never a name (a name lookup races the tables' restore at boot: 03:35Z)
  defp find(api, slug, cwd) do
    case own_topic(api) do
      id when is_binary(id) -> find_own(api, id)
      _ -> find_by(api, slug, cwd)
    end
  end

  defp own_topic(api) do
    Code.ensure_loaded(api)
    if function_exported?(api, :own_topic, 0), do: api.own_topic()
  end

  defp find_own(api, id) do
    rows = for s <- api.sessions(), s["role"] in ["manager", "root"], s["topic"] == id, do: s
    {live, ended} = Enum.split_with(rows, &(&1["status"] not in @finished))

    cond do
      live != [] -> moved_mgr(api, Enum.find(live, &(&1["role"] == "manager")) || hd(live))
      ended != [] -> {:error, ended_text(api, hd(ended))}
      true -> :none
    end
  end

  # topic_open.qnt FINISHED_ANSWER: an ended topic is never re-created under its own name
  defp ended_text(api, mgr),
    do:
      "topic #{human(api, mgr)} has ended (its manager #{mgr["id"]} is #{mgr["status"]}): open another topic " <>
        "under a new name"

  defp find_by(api, slug, cwd) do
    mgrs =
      for s <- api.sessions(),
          s["role"] in ["manager", "root"],
          s["status"] not in @finished,
          do: s

    here = Enum.filter(mgrs, &same_dir?(&1["cwd"], cwd))
    {here, busy} = if slug, do: by_slug(api, here, slug), else: {here, []}

    cond do
      match?([_], here) ->
        moved_mgr(api, hd(here))

      here != [] ->
        {:error, "several topics in #{cwd}: #{Enum.map_join(here, ", ", &display(api, &1))} (name one)"}

      # topic_open.qnt NAME_WAIT: a topic whose name is not readable yet may be the one asked for
      busy != [] ->
        {:retry, "the topic tables of #{Enum.map_join(busy, ", ", & &1["topic"])} are still loading; try again shortly"}

      true ->
        moved_or_none(api, slug, cwd)
    end
  end

  # the managers matching `slug` by their row, else by their topic's current name (after a rename the row keeps
  # the old slug), and those whose name could not be read yet
  defp by_slug(api, mgrs, slug) do
    {hit, rest} =
      Enum.split_with(mgrs, &(slug in [&1["slug"], &1["name"], &1["topic"]] or slug_of(&1["topic"]) == slug))

    named = Enum.map(rest, &{&1, name_of(api, &1["topic"])})
    hit = hit ++ for({m, {:ok, n}} <- named, slugify(n) == slug, do: m)
    {hit, for({m, :busy} <- named, do: m)}
  end

  defp name_of(api, tid) do
    cond do
      function_exported?(api, :name_state, 1) -> api.name_state(tid)
      function_exported?(api, :topic_name, 1) -> if n = api.topic_name(tid), do: {:ok, n}, else: :none
      true -> :none
    end
  end

  # a topic a node owns has no manager here: an old pjcode must be told, not given a second topic of that name (W11)
  defp moved_or_none(api, slug, cwd) do
    found = if function_exported?(api, :moved, 2), do: api.moved(slug, cwd), else: Owner.moved(slug, cwd)

    case found do
      {:ok, row} -> {:moved, row}
      {:several, rows} -> {:error, several_text(rows, cwd)}
      _ -> :none
    end
  end

  # topics may share a folder: when more than one node topic matches, say which and never create another one
  defp several_text(rows, cwd) do
    names = Enum.map_join(rows, ", ", &(&1["slug"] || &1["topic"]))
    "several topics in #{cwd}: #{names} (run pjcode with no name and pick one)"
  end

  # a manager row of a moved topic stays (paused) on the live node after the window: the topic lives on its node
  defp moved_mgr(api, mgr) do
    found =
      if function_exported?(api, :moved_topic, 1),
        do: api.moved_topic(mgr["topic"]),
        else: Owner.moved_topic(mgr["topic"])

    case found do
      {:ok, row} -> {:moved, row}
      _ -> {:ok, mgr}
    end
  end

  defp display(api, mgr) do
    named = if function_exported?(api, :topic_name, 1), do: api.topic_name(mgr["topic"])

    [mgr["slug"], named && slugify(named), slug_of(mgr["topic"])]
    |> Enum.find(&(is_binary(&1) and &1 != "" and not String.match?(&1, ~r/^t_[0-9A-Z]{20,}$/))) || mgr["name"] ||
      mgr["topic"]
  end

  # the TUI footer's label: the topic's own name as written ("jcode"), else its display slug
  defp human(api, mgr, slug \\ nil) do
    named = if function_exported?(api, :topic_name, 1), do: api.topic_name(mgr["topic"])
    if is_binary(named) and named != "", do: named, else: slug || display(api, mgr)
  end

  @doc "Env for a TUI attached to any session of a topic (children too): `POLIANKA_TOPIC_NAME=<name>`, or [] if unknown."
  def name_env(sid, api \\ __MODULE__) do
    case Enum.find(api.sessions(), &(&1["id"] == sid)) do
      %{"topic" => t} = s when is_binary(t) ->
        ["POLIANKA_TOPIC_NAME=" <> human(api, s), "JCODE_SESSION_LABEL=" <> human(api, s)]

      _ ->
        []
    end
  rescue
    _ -> []
  catch
    :exit, _ -> []
  end

  defp slugify(n),
    do: n |> String.replace(~r/[^A-Za-z0-9]+/, "-") |> String.trim("-") |> String.downcase() |> String.slice(0, 40)

  # native ids are `<slug>-<6 hex>` (Topic.Create)
  defp slug_of(t) when is_binary(t), do: String.replace(t, ~r/-[0-9a-f]{6}$/, "")
  defp slug_of(_), do: nil

  # ------------------------------------------------------------ live

  defp live(api, mgr, slug, created, opts) do
    sid = mgr["id"]

    with :ok <- attach_op(api, mgr, nil),
         :ok <- ensure_live(api, mgr),
         {:ok, i} <- await_jsid(api, sid, deadline(opts)) do
      home = i[:home] || mgr["home"]
      run = i[:run] || mgr["run"]
      jsid = i[:jsid] || mgr["jsid"]

      if Enum.all?([home, run, jsid], &is_binary/1),
        do:
          {:ok,
           %{
             slug: slug || display(api, mgr),
             name: human(api, mgr, slug),
             topic: mgr["topic"],
             manager: sid,
             home: home,
             run: run,
             jsid: jsid,
             created: created
           }},
        else:
          {:error,
           "manager #{sid} has no jcode session yet (home #{inspect(home)}, run #{inspect(run)}); try again shortly"}
    end
  end

  defp ensure_live(_api, %{"status" => s}) when s in @live, do: :ok

  defp ensure_live(api, mgr) do
    c = %{
      "op" => "resume",
      "session" => mgr["id"],
      "topic" => mgr["topic"],
      "args" => %{"node" => mgr["id"], "reason" => "manual"},
      "actor" => "lili",
      "via" => "cli",
      "wait_ms" => 60_000
    }

    case api.handle(c) do
      %{"accepted" => false} = r -> {:error, "could not start manager #{mgr["id"]}: #{r["error"]}"}
      _ -> :ok
    end
  end

  defp await_jsid(api, sid, dl) do
    i = api.info(sid) || %{}

    cond do
      is_binary(i[:jsid]) ->
        {:ok, i}

      System.monotonic_time(:millisecond) > dl ->
        {:ok, i}

      true ->
        Process.sleep(250)
        await_jsid(api, sid, dl)
    end
  end

  defp deadline(opts), do: System.monotonic_time(:millisecond) + Keyword.get(opts, :wait_ms, 60_000)

  # ------------------------------------------------------------ create

  defp create_open(api, slug, cwd, opts) do
    host = opts[:host] || Polianka.CLI.default_edge()

    case api.create(slug, host: host, cwd: cwd, slug: slug, explicit: true) do
      {:ok, %{topic: t, manager: m} = r} ->
        mgr = Enum.find(api.sessions(), &(&1["id"] == m)) || %{"id" => m, "topic" => t, "status" => "starting"}
        # a racing open created it first (topic_open.qnt CREATE_SERIAL): attach to that one, it is not new
        if r[:existing],
          do: live(api, mgr, slug, false, opts),
          else: live(api, Map.put(mgr, "slug", slug), slug, true, opts)

      {:error, e} ->
        {:error, "creating topic #{slug}: #{if is_binary(e), do: e, else: inspect(e)}"}
    end
  end
end
