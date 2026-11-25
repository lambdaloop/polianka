defmodule Polianka.CLI.Open do
  @moduledoc """
  `polianka topic open [slug]` (and `bin/pjcode <slug>`, alias `bin/polianka-jcode`): the TS-free replacement of
  `polianka-jcode` (TS ext/host/jcode-root.ts `elixirHosted`). Runs on the edge node via
  `bin/polianka` → `Polianka.CLI.rpc`, so no dist cookie ever reaches a session.

  1. Find the topic of the caller's folder: a manager in `Edge.Runtime.sessions/0` whose `cwd`
     is the folder (and whose slug/name/topic matches `slug` when given), else the TS root
     home's `elixir-adopt.json` (`<state>/jcode/<sha256(cwd \\0 slug)[0,16]>`, phase `adopted`).
  2. Ensure the manager is live (runtime `resume`, waits for the start) and read its
     home/run/jsid from `Session.Server.info/1` (the spec / adopt record as fallback).
  3. Reply `exec` with the TUI argv exactly as elixirHosted spawns it:
     `env JCODE_HOME=<home> POLIANKA_JCODE_MANAGER_TOPIC=<slug> JCODE_EXTERNAL_SERVER=1
      <jcode> --no-update --socket <run>/jcode.sock --resume <jsid>`.

  No topic here and a slug given: a native topic is created (`Polianka.Topic.create/2`, its
  manager spawned on this edge with `cwd` = the folder and `slug`), then opened.

  The backend is a module (`opts[:api]`, default this module) with `sessions() :: [map]`,
  `handle(cmd) :: map`, `info(sid) :: map | nil`, `create(name, kw) :: {:ok, %{topic, manager}}`.
  """

  alias Polianka.Edge.Runtime

  @live ~w(starting working idle waiting blocked running waiting_ask)
  @slug ~r/^[a-z0-9][a-z0-9-]{0,39}$/

  # ------------------------------------------------------------ default backend

  def sessions, do: Runtime.sessions() |> Map.values()
  def handle(cmd), do: Runtime.handle(cmd)

  def info(sid) do
    Polianka.Session.Server.info(sid)
  catch
    :exit, _ -> nil
  end

  def create(name, kw), do: Polianka.Topic.create(name, kw)

  @doc "The topic's human name (its `topics` row), nil when unknown: what pjcode and the TUI show, never the id."
  def topic_name(tid) when is_binary(tid) do
    case Polianka.Topic.rows(tid, "topics", 2_000) do
      {:ok, l} when is_list(l) -> Enum.find_value(l, &(&1["id"] == tid && is_binary(&1["name"]) && &1["name"] != "" && &1["name"]))
      _ -> nil
    end
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  def topic_name(_), do: nil

  # ------------------------------------------------------------ open

  @doc """
  Returns `{:ok, %{slug, topic, manager, home, run, jsid, created}}` or `{:error, msg}`.
  Options: `:api`, `:state_dir`, `:host` (edge for a new topic), `:wait_ms` (jsid wait, 60 s).
  """
  def resolve(slug, cwd, opts \\ []) do
    api = opts[:api] || __MODULE__

    cond do
      not is_binary(cwd) or cwd == "" -> {:error, "no working directory"}
      slug != nil and not Regex.match?(@slug, slug) -> {:error, "bad topic slug #{inspect(slug)} (want [a-z0-9][a-z0-9-]{0,39})"}
      true ->
        case find(api, slug, cwd, opts) do
          {:ok, mgr, adopt} -> live(api, mgr, adopt, slug, false, opts)
          {:error, _} = e -> e
          {:ts, home} -> move_from_ts(api, slug, cwd, home, opts)
          :none when slug == nil -> {:error, "no topic in #{cwd}; run `polianka topic open <slug>` here to create one"}
          :none -> create_open(api, slug, cwd, opts)
        end
    end
  end

  @doc "The `exec` argv attaching the jcode TUI (elixirHosted)."
  def argv(%{home: home, run: run, jsid: jsid} = r, env \\ %{}) do
    bin = channel_bin(env["JCODE_BIN"] || env["POLIANKA_JCODE_BIN"] || env["PE_JCODE_BIN"] || "jcode")

    ["env", "JCODE_HOME=" <> home, "POLIANKA_JCODE_MANAGER_TOPIC=" <> (r[:slug] || r[:topic]),
     "POLIANKA_TOPIC_NAME=" <> (r[:name] || r[:slug] || r[:topic]), "JCODE_SESSION_LABEL=" <> (r[:name] || r[:slug] || r[:topic]),
     "JCODE_EXTERNAL_SERVER=1",
     bin, "--no-update", "--socket", Path.join(run, "jcode.sock"), "--resume", jsid]
  end

  @doc """
  CLI verb `polianka topic close [slug]` (pjcode close): close the folder's topic on purpose. Every live session of
  the topic, children and manager, is queued to stop once its own turn has ended (nothing is cut); the children are
  resumed on the current jcode build when the manager is opened again. Returns `{:print, text}` or `{:error, msg}`.
  """
  def close(slug, cwd, opts \\ []) do
    api = opts[:api] || __MODULE__

    cond do
      not is_binary(cwd) or cwd == "" -> {:error, "polianka: no working directory"}
      slug != nil and not Regex.match?(@slug, slug) -> {:error, "polianka: bad topic slug #{inspect(slug)}"}
      true ->
        case find(api, slug, cwd, opts) do
          {:ok, %{"topic" => topic} = mgr, _} when is_binary(topic) ->
            c = %{"op" => "close_topic", "topic" => topic, "args" => %{"topic" => topic}, "actor" => "lili", "via" => "cli"}

            case api.handle(c) do
              %{"accepted" => false} = r -> {:error, "polianka: could not close topic: #{r["error"]}"}
              %{"queued" => [_ | _] = q} -> {:print, "closing topic #{slug || display(api, mgr)}: #{length(q)} session(s) stop when their turn ends; open it again to resume them on the current jcode build"}
              _ -> {:print, "topic #{slug || display(api, mgr)} has no live session"}
            end

          {:error, _} = e -> e
          _ -> {:error, "polianka: no topic in #{cwd} to close"}
        end
    end
  rescue
    e -> {:error, "polianka: " <> Exception.message(e)}
  catch
    :exit, r -> {:error, "polianka: edge busy or down (#{inspect(r, limit: 5)})"}
  end

  @doc "CLI verb: `{:exec, argv}` or `{:error, msg}`."
  def run(slug, cwd, env \\ %{}, opts \\ []) do
    case resolve(slug, cwd, opts) do
      {:ok, r} -> {:exec, argv(r, env)}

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

  @doc "The TS root home of a folder + slug (jcode-root.ts: sha256(cwd \\0 slug)[0,16] under `<state>/jcode`)."
  def ts_home(cwd, slug, state_dir \\ nil) do
    key = :crypto.hash(:sha256, [cwd, 0, slug]) |> Base.encode16(case: :lower) |> binary_part(0, 16)
    Path.join([state_dir || default_state_dir(), "jcode", key])
  end

  defp default_state_dir, do: System.get_env("POLIANKA_STATE_DIR") || Path.expand("~/.local/state/polianka")

  # ------------------------------------------------------------ list

  @doc """
  The topics of a folder for pjcode's picker (like jcode's bare `/topic`): Elixir managers whose
  `cwd` is the folder, plus TS registry topics under `<cwd>/dev/topics/*/sessions.json` that the
  Elixir host does not run yet. Newest first: `[%{slug, topic, status, updated, host}]`.
  """
  def list(cwd, opts \\ []) do
    api = opts[:api] || __MODULE__
    mgrs = for s <- api.sessions(), s["role"] in ["manager", "root"], s["cwd"] == cwd,
               s["status"] not in ["complete", "killed", "dead", "released"], do: s

    elixir =
      for m <- mgrs do
        %{slug: display(api, m), topic: m["topic"], status: m["status"] || "",
          updated: to_string(m["updated_at"] || m["started_at"] || ""), host: "elixir"}
      end

    known = MapSet.new(Enum.flat_map(elixir, &[&1.slug, &1.topic]))

    ts =
      for f <- Path.wildcard(Path.join([cwd, "dev", "topics", "*", "sessions.json"])),
          reg = read_json(f), is_map(reg),
          root = Enum.find(List.wrap(reg["sessions"]), &(is_map(&1) and &1["id"] == reg["root_session"])),
          is_map(root), is_binary(root["name"]) and root["name"] != "",
          not MapSet.member?(known, root["name"]) and not MapSet.member?(known, reg["topic"]) do
        %{slug: root["name"], topic: reg["topic"], status: to_string(root["status"] || ""),
          updated: Enum.max([to_string(reg["updated_at"] || ""), to_string(root["updated_at"] || "")]), host: "ts"}
      end

    (elixir ++ ts) |> Enum.uniq_by(& &1.slug) |> Enum.sort_by(&{&1.updated, &1.slug}, :desc)
  end

  @doc "CLI verb `topic list`: one tab-separated line per topic (slug, host, status, updated)."
  def list_text(cwd, opts \\ []) do
    {:print, Enum.map_join(list(cwd, opts), "\n", &Enum.join([&1.slug, &1.host, &1.status, &1.updated], "\t"))}
  rescue
    e -> {:error, "polianka: " <> Exception.message(e)}
  catch
    :exit, r -> {:error, "polianka: edge busy or down (#{inspect(r, limit: 5)})"}
  end

  defp read_json(f) do
    with {:ok, %{size: n}} when n < 16_777_216 <- File.stat(f), {:ok, b} <- File.read(f), {:ok, v} <- JSON.decode(b), do: v, else: (_ -> nil)
  end

  # ------------------------------------------------------------ find

  defp find(api, slug, cwd, opts) do
    mgrs = for s <- api.sessions(), s["role"] in ["manager", "root"], s["status"] not in ["complete", "killed", "dead", "released"], do: s
    here = Enum.filter(mgrs, &(&1["cwd"] == cwd))
    here = if slug, do: Enum.filter(here, &(slug in [&1["slug"], &1["name"], &1["topic"]] or slug_of(&1["topic"]) == slug or display(api, &1) == slug)), else: here
    adopt = if slug, do: adopt_record(ts_home(cwd, slug, opts[:state_dir]))

    cond do
      adopt != nil ->
        m = adopt["manager"]
        mgr = Enum.find(mgrs, &(&1["id"] == m["id"])) || Enum.find(mgrs, &(&1["topic"] == adopt["topic"]))
        {:ok, mgr || %{"id" => m["id"], "topic" => adopt["topic"], "status" => "unknown"}, Map.put(m, "slug", slug)}

      match?([_], here) ->
        {:ok, hd(here), nil}

      here != [] ->
        {:error, "several topics in #{cwd}: #{Enum.map_join(here, ", ", &display(api, &1))} (name one)"}

      # a topic the TS host still owns (never moved, or rolled back): move it, never create a second one
      slug != nil and File.exists?(Path.join(ts_home(cwd, slug, opts[:state_dir]), "topic.json")) ->
        {:ts, ts_home(cwd, slug, opts[:state_dir])}

      true ->
        :none
    end
  end

  defp adopt_record(home) do
    with {:ok, bin} <- File.read(Path.join(home, "elixir-adopt.json")),
         {:ok, %{"phase" => "adopted", "topic" => t, "manager" => %{"id" => id, "jsid" => j, "run" => r}} = rec}
         when is_binary(t) and is_binary(id) and is_binary(j) and is_binary(r) <- JSON.decode(bin) do
      put_in(rec, ["manager", "home"], rec["manager"]["home"] || home)
    else
      _ -> nil
    end
  end

  # what a topic is called on screen: its slug, else its human name, else a native id's slug part; never a bare
  # `t_…` id (an adopted TS topic has no slug and an id with no slug in it)
  defp display(api, mgr) do
    named = if function_exported?(api, :topic_name, 1), do: api.topic_name(mgr["topic"])
    [mgr["slug"], named && slugify(named), slug_of(mgr["topic"])]
    |> Enum.find(&(is_binary(&1) and &1 != "" and not String.match?(&1, ~r/^t_[0-9A-Z]{20,}$/))) || mgr["name"] || mgr["topic"]
  end

  # the TUI footer's label: the topic's own name as written ("jcode"), else its display slug
  defp human(api, mgr, slug \\ nil) do
    named = if function_exported?(api, :topic_name, 1), do: api.topic_name(mgr["topic"])
    if is_binary(named) and named != "", do: named, else: slug || display(api, mgr)
  end

  @doc "Env for a TUI attached to any session of a topic (children too): `POLIANKA_TOPIC_NAME=<name>`, or [] if unknown."
  def name_env(sid, api \\ __MODULE__) do
    case Enum.find(api.sessions(), &(&1["id"] == sid)) do
      %{"topic" => t} = s when is_binary(t) -> ["POLIANKA_TOPIC_NAME=" <> human(api, s), "JCODE_SESSION_LABEL=" <> human(api, s)]
      _ -> []
    end
  rescue
    _ -> []
  catch
    :exit, _ -> []
  end

  defp slugify(n), do: n |> String.replace(~r/[^A-Za-z0-9]+/, "-") |> String.trim("-") |> String.downcase() |> String.slice(0, 40)

  # native ids are `<slug>-<6 hex>` (Topic.Create)
  defp slug_of(t) when is_binary(t), do: String.replace(t, ~r/-[0-9a-f]{6}$/, "")
  defp slug_of(_), do: nil

  # ------------------------------------------------------------ live

  defp live(api, mgr, adopt, slug, created, opts) do
    sid = mgr["id"]

    with :ok <- ensure_live(api, mgr),
         {:ok, i} <- await_jsid(api, sid, deadline(opts)) do
      home = i[:home] || mgr["home"] || (adopt && adopt["home"])
      run = i[:run] || mgr["run"] || (adopt && adopt["run"])
      jsid = i[:jsid] || mgr["jsid"] || (adopt && adopt["jsid"])

      if Enum.all?([home, run, jsid], &is_binary/1),
        do: {:ok, %{slug: slug || display(api, mgr), name: human(api, mgr, slug), topic: mgr["topic"], manager: sid, home: home, run: run, jsid: jsid, created: created}},
        else: {:error, "manager #{sid} has no jcode session yet (home #{inspect(home)}, run #{inspect(run)}); try again shortly"}
    end
  end

  defp ensure_live(_api, %{"status" => s}) when s in @live, do: :ok

  defp ensure_live(api, mgr) do
    c = %{"op" => "resume", "session" => mgr["id"], "topic" => mgr["topic"], "args" => %{"node" => mgr["id"], "reason" => "manual"},
          "actor" => "lili", "via" => "cli", "wait_ms" => 60_000}

    case api.handle(c) do
      %{"accepted" => false} = r -> {:error, "could not start manager #{mgr["id"]}: #{r["error"]}"}
      _ -> :ok
    end
  end

  defp await_jsid(api, sid, dl) do
    i = api.info(sid) || %{}

    cond do
      is_binary(i[:jsid]) -> {:ok, i}
      System.monotonic_time(:millisecond) > dl -> {:ok, i}
      true -> Process.sleep(250); await_jsid(api, sid, dl)
    end
  end

  defp deadline(opts), do: System.monotonic_time(:millisecond) + Keyword.get(opts, :wait_ms, 60_000)

  # ------------------------------------------------------------ move a TS-hosted topic

  @doc false
  def adopt(cwd, slug), do: Polianka.Adopt.to_elixir(cwd, slug, timeout_ms: 60_000)

  defp move_from_ts(api, slug, cwd, home, opts) do
    if Code.ensure_loaded?(api) and function_exported?(api, :adopt, 2) do
      case api.adopt(cwd, slug) do
        {:ok, _} ->
          case find(api, slug, cwd, opts) do
            {:ok, mgr, adopt} -> live(api, mgr, adopt, slug, false, opts)
            _ -> {:error, "moved topic #{slug} to the Elixir hub but found no manager for it in #{home}"}
          end

        other ->
          {:error, "topic #{slug} is still on the TS host and moving it failed: #{inspect(other, limit: 8)}"}
      end
    else
      {:error, "topic #{slug} is still on the TS host (#{home}); move it with scripts/adopt.sh first"}
    end
  end

  # ------------------------------------------------------------ create

  defp create_open(api, slug, cwd, opts) do
    host = opts[:host] || Polianka.CLI.default_edge()

    case api.create(slug, host: host, cwd: cwd, slug: slug) do
      {:ok, %{topic: t, manager: m}} ->
        mgr = Enum.find(api.sessions(), &(&1["id"] == m)) || %{"id" => m, "topic" => t, "status" => "starting"}
        live(api, Map.put(mgr, "slug", slug), nil, slug, true, opts)

      {:error, e} ->
        {:error, "creating topic #{slug}: #{if is_binary(e), do: e, else: inspect(e)}"}
    end
  end
end
