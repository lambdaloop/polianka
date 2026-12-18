defmodule Polianka.Access do
  @moduledoc """
  THE access of a session: what its sandbox really lets it do (access review option A).

  One module computes it, everyone reads it:

    * the edge builds the record from the sandbox spec when the daemon (re)launches
      (`from_spec/2`, called by `Polianka.Jcode.Daemon.sandbox_spec/4`), stores it in
      `<run>/sandbox.json` under `"access"` and announces it as `sandbox.changed`
      `effective_access` (core projects it into `sessions.effective_access`);
    * edge readers (broker roots, private /tmp) use `of/2`;
    * core readers (spawn, UI) use `of_row/1` on the projected session row;
    * a planned child's access is `for_spawn/3`, compared to its parent with `within?/2`.

  Without a sandbox record (sandbox off, a session not launched yet) the declared access is
  resolved lexically (`from_declared/4`, `source: "declared"`).

  Record (string keys, JSON-safe):

    * `"rw"`: absolute folders the session may write and delete in (its access writes, commit
      git dirs, scratch/worktrees; not its private tmp, not the daemon's own run dir / home);
    * `"nodelete"`: data_write folders (create and append, never delete);
    * `"tmp"`: `%{"host", "inside"}` the private tmp, or nil; `"host"`: daemon-owned dirs;
    * `"ro"`: read-only overlays inside rw, `"masked"`: hidden paths;
    * declared fields: `"write"`, `"data_write"`, `"commit"`, `"network"`, `"jobs"`,
      `"job_hosts"`, `"credentials"` (the named credentials held, `Polianka.Sandbox.CredMasks`) (so access lines and old readers keep working);
    * `"profile"`, `"landlock"`, `"argv_sha"`, `"root"`, `"cwd"`, `"session"`;
    * `"source"`: `sandbox` | `declared` | `spawn_plan` | `none`; `"lines"` for the UI.
  """
  alias Polianka.Access.Policy

  @schema "polianka.access/1"
  @blank %{
    "read" => ["**"],
    "write" => [],
    "commit" => false,
    "network" => "off",
    "jobs" => false,
    "job_hosts" => [],
    "data_write" => [],
    "credentials" => [],
    "notes" => nil
  }
  @glob ~r/[*?\[{]/

  def schema, do: @schema

  @doc "The empty declared access (editor default: nothing beyond reading)."
  def blank, do: @blank

  @doc """
  The template of a declared access for a session's settings (a map with `"access"`, `"pace"`,
  `"plan"`) or, for legacy rows and callers, a preset name, and its role (TS templateFor).

  `code` grants a commit, `jobs` jobs, `read` and `data` nothing by themselves (data paths are
  listed per session), Pace together keeps the network to the hub, a reviewer is hub-only.
  """
  def template(%{} = settings, role) do
    s = Polianka.Settings.normalize(settings)
    tags = s["access"]
    base = %{@blank | "network" => "on"}

    if role == "reviewer" do
      %{base | "network" => "hub-only"}
    else
      %{
        base
        | "commit" => "code" in tags,
          "jobs" => "jobs" in tags,
          "network" => if("code" in tags and s["pace"] == "together", do: "hub-only", else: "on")
      }
    end
  end

  def template(mode, role), do: template(Polianka.Settings.preset(mode) || Polianka.Settings.preset("research"), role)

  # ------------------------------------------------------------------ compute

  @doc "The record of a built sandbox spec (`Polianka.Sandbox.build/2`) for input `inp`."
  def from_spec(spec, inp \\ %{}) do
    eff = spec.effective
    acc = spec.inputs.access
    all = eff.writes ++ eff.always
    host = for a <- eff.always, a.kind == :host, do: a.path
    data = for w <- eff.writes, w.kind == :data_write, do: w.path
    rw = for x <- all, x.kind not in [:host, :tmp, :data_write], uniq: true, do: x.path

    rec(acc, %{
      "source" => "sandbox",
      "session" => spec[:session] || inp[:session],
      "profile" => spec.profile,
      "rw" => rw,
      "nodelete" => Enum.uniq(data) -- rw,
      "tmp" => %{"host" => eff.tmp.host, "inside" => eff.tmp.inside},
      "host" => host,
      "ro" => spec.ro_overlays,
      "masked" => spec.masked,
      "landlock" => spec.landlock,
      "argv_sha" => spec.argv_sha,
      "root" => eff.root,
      "cwd" => eff.cwd
    })
  end

  @doc """
  The record of a declared access without a sandbox: entries resolved lexically against `root`
  (relative entries, `**`, a glob's static folder), cwd entries against `cwd`.
  """
  def from_declared(acc, root, cwd \\ nil, source \\ "declared") do
    acc = strkeys(acc)
    root = root && Path.expand(root)
    cwd = (cwd && Path.expand(cwd, root || "/")) || root

    write =
      case acc["write"] do
        false -> []
        w when w in [nil, true] -> List.wrap(cwd)
        w -> List.wrap(w)
      end

    rw = for w <- write, is_binary(w), p = resolve(w, root, cwd), uniq: true, do: p
    data = for w <- List.wrap(acc["data_write"]), is_binary(w), p = resolve(w, root, cwd), uniq: true, do: p

    rec(Map.put(acc, "write", write), %{
      "source" => source,
      "profile" => nil,
      "rw" => rw,
      "nodelete" => data -- rw,
      "tmp" => nil,
      "host" => [],
      "ro" => [],
      "masked" => [],
      "landlock" => false,
      "root" => root,
      "cwd" => cwd
    })
  end

  @doc "No access at all (an unknown session: every request is refused)."
  def none,
    do:
      rec(%{"write" => []}, %{
        "source" => "none",
        "rw" => [],
        "nodelete" => [],
        "tmp" => nil,
        "host" => [],
        "ro" => [],
        "masked" => []
      })

  @doc """
  What a planned child gets (`SpawnPlan` access): its declared access resolved against the topic
  `root` (the child's own dirs and private tmp come on top at launch).
  """
  def for_spawn(plan_access, root, cwd \\ nil) do
    acc = strkeys(plan_access)
    from_declared(acc, root, cwd || (acc["cwd"] && Path.join(root || "/", acc["cwd"])), "spawn_plan")
  end

  defp rec(acc, extra) do
    acc = strkeys(acc)

    decl = %{
      "write" => List.wrap(acc["write"]) |> Enum.filter(&is_binary/1),
      "data_write" => List.wrap(acc["data_write"]),
      "commit" => acc["commit"] == true,
      "network" => net(acc["network"]),
      "jobs" => acc["jobs"] == true or List.wrap(acc["job_hosts"]) != [],
      "job_hosts" => List.wrap(acc["job_hosts"]),
      "credentials" => Polianka.Sandbox.CredMasks.known(acc["credentials"])
    }

    r = Map.merge(decl, extra) |> Map.put("access_schema", @schema) |> Map.put("record_v", 2)

    with_lines(r) |> json_safe()
  end

  @doc "A record map with its `\"lines\"` (what the UI lists) recomputed from its rw, nodelete, tmp and host."
  def with_lines(r) do
    Map.put(r, "lines", %{
      "writes" => r["rw"] ++ Enum.map(r["nodelete"], &(&1 <> " (no delete)")),
      "always" => List.wrap(get_in(r, ["tmp", "host"])) ++ r["host"]
    })
  end

  @doc """
  The job-route patterns a record's `job_hosts` stand for: `"host: prog prog"` (a host alone gets
  the job scheduler's commands, `bsub bjobs bkill bpeek ...` under LSF, nothing without a scheduler;
  `"*"` allows any host and program). A jobs route
  runs at once through `hub_run_approved`, no card: the host list is the grant.
  """
  def job_patterns(r) do
    progs = Polianka.Scheduler.programs()

    for h <- List.wrap(r["job_hosts"]),
        is_binary(h),
        h = String.trim(h),
        h != "",
        h == "*" or String.contains?(h, ":") or progs != [] do
      cond do
        h == "*" -> "*"
        String.contains?(h, ":") -> h
        true -> h <> ": " <> Enum.join(progs, " ")
      end
    end
  end

  defp net(n) when n in [true, nil], do: "on"
  defp net(n) when n in [false, "off"], do: "off"
  defp net(n) when is_binary(n), do: if(Policy.level?(n), do: n, else: "on")
  defp net(_), do: "on"

  # a relative entry is relative to the session's working dir (`cwd`, else `root`); `**` is the root
  defp resolve(entry, root, cwd) do
    base = cwd || root

    abs =
      cond do
        String.starts_with?(entry, "/") -> entry
        entry == "**" -> root
        entry in [".", ""] -> base
        base == nil -> nil
        true -> Path.join(base, entry)
      end

    abs && static_prefix(Path.expand(abs))
  end

  @doc """
  One spelling of a path entry: absolute, relative entries against `cwd`, a glob reduced to its
  folder, and symlinks resolved (a /home path and its /groups target are the same folder).
  """
  def canon(entry, cwd) when is_binary(entry) do
    case resolve(entry, cwd, cwd) do
      nil ->
        nil

      p ->
        case Polianka.PathSafe.realpath_loose(p) do
          {:ok, r} -> r
          _ -> p
        end
    end
  end

  defp static_prefix(p) do
    case Regex.run(@glob, p, return: :index) do
      nil ->
        p

      [{i, _}] ->
        case p |> binary_part(0, i) |> Path.dirname() do
          "." -> "/"
          d -> d
        end
    end
  end

  # ------------------------------------------------------------------ read

  @doc "Is this a record (or a JSON string of one)?"
  def record?(%{"access_schema" => @schema}), do: true
  def record?(_), do: false

  @doc "The record in `<run>/sandbox.json`, or nil (legacy files without `access`: from rw/tmp)."
  def read(run) when is_binary(run) do
    with {:ok, bin} <- Polianka.Fs.read(Path.join(run, "sandbox.json")), {:ok, %{} = m} <- JSON.decode(bin) do
      case m["access"] do
        %{} = a -> if record?(a), do: a
        _ -> legacy(m, run)
      end
    else
      _ -> nil
    end
  end

  def read(_), do: nil

  defp legacy(%{"rw" => rw} = m, run) when is_list(rw) do
    tmp =
      case m["tmp"] do
        %{"host" => h} = t when is_binary(h) -> t
        _ -> nil
      end

    rec(%{}, %{
      "source" => "sandbox",
      "profile" => m["profile"],
      "rw" => Enum.filter(rw, &is_binary/1) -- [run],
      "nodelete" => [],
      "tmp" => tmp,
      "host" => [run],
      "ro" => m["ro_overlays"] || [],
      "masked" => m["masked"] || [],
      "landlock" => m["landlock"] == true,
      "argv_sha" => m["argv_sha"]
    })
  end

  defp legacy(_, _), do: nil

  @doc """
  Edge: the access of session `sid`. Its daemon's sandbox record when there is one, else its
  registry access (declared), else `none/0`. Opts: `:info` (`Session.Server.info/1`),
  `:registry` (`Broker.Glue.session_info/1`).
  """
  def of(sid, opts \\ []) do
    info = opts[:info] || (&Polianka.Session.Server.info/1)
    reg = opts[:registry] || (&Polianka.Broker.Glue.session_info/1)
    i = safe(info, sid)
    run = i && (i[:run] || i["run"])
    home = i && (i[:home] || i["home"])

    case read(run) do
      %{} = r ->
        skip = Enum.reject([run, home], &is_nil/1)
        Map.update!(r, "rw", &(&1 -- skip))

      nil ->
        registry_access(safe(reg, sid), sid)
    end
  end

  defp registry_access(%{} = s, sid) do
    Policy.effective_map(s["access"] || %{}, %{root: s["repo"] || s["cwd"], cwd: s["cwd"]})
    |> Map.put("session", sid)
  end

  defp registry_access(_, _), do: none()

  defp safe(f, sid) do
    case f.(sid) do
      %{} = m -> m
      _ -> nil
    end
  catch
    _, _ -> nil
  end

  @doc """
  Core: the access of a projected session row. Its published record (`effective_access`) when
  there is one, else its declared `access` resolved against `root` (default the row's cwd).
  """
  def of_row(row, root \\ nil)
  def of_row(nil, _), do: nil

  def of_row(row, root) do
    case dec(row["effective_access"]) do
      %{} = e -> if record?(e), do: e, else: declared_row(row, root)
      _ -> declared_row(row, root)
    end
  end

  defp declared_row(row, root) do
    acc = dec(row["access"]) || %{}

    Policy.effective_map(acc, %{root: root || row["cwd"], cwd: row["cwd"]})
    |> Map.put("session", row["id"])
  end

  defp dec(v) when is_binary(v),
    do:
      (case JSON.decode(v) do
         {:ok, x} -> x
         _ -> nil
       end)

  defp dec(v), do: v

  # ------------------------------------------------------------------ query

  @doc "Every folder the session may write in (rw, data, private tmp): the broker's roots."
  def writable(nil), do: []
  def writable(r), do: Enum.uniq(r["rw"] ++ r["nodelete"] ++ List.wrap(get_in(r, ["tmp", "host"])))

  @doc """
  The session's own folders, writable whatever its access (TS parity): `dev/sessions/<name>`
  under each of `bases` (topic folder, cwd). Pure: nothing is created.
  """
  def own_dirs(name, bases) do
    if Polianka.PathSafe.valid_name?(name),
      do:
        bases |> Enum.reject(&(&1 in [nil, ""])) |> Enum.map(&Path.join([&1, "dev", "sessions", name])) |> Enum.uniq(),
      else: []
  end

  @doc """
  Every host folder a session's watch checks and log reads may touch (edge `host_scope`): its
  record's `writable/1`, its cwd, its `own_dirs/2`, its run dir and run/tmp, its private tmp.
  `ctx`: `:cwd`, `:name`, `:topic_root`, `:run`, `:private_tmp` (each may be nil).
  """
  def host_roots(rec, ctx) do
    cwd = ctx[:cwd]
    run = ctx[:run]
    own = own_dirs(ctx[:name], [cwd, ctx[:topic_root]])

    (writable(rec) ++ [cwd | own] ++ [run, run && Path.join(run, "tmp"), ctx[:private_tmp]])
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end

  @doc "The host folder at the session's /tmp, or nil."
  def tmp_host(%{"tmp" => %{"host" => h, "inside" => "/tmp"}}) when is_binary(h), do: h
  def tmp_host(_), do: nil

  @doc "A path as the session sees it, onto the host: /tmp/... is its private tmp."
  def host_path(r, p) when is_binary(p) do
    case tmp_host(r) do
      nil ->
        p

      t ->
        cond do
          p == "/tmp" ->
            t

          String.starts_with?(p, "/tmp/") and not String.starts_with?(p, t) ->
            Path.join(t, String.replace_prefix(p, "/tmp/", ""))

          true ->
            p
        end
    end
  end

  @doc "May the session `:read`, `:write` or `:delete` `path` (absolute, as the session sees it)?"
  def covers?(nil, _, _), do: false

  def covers?(r, path, op) when is_binary(path) do
    raw = Path.expand(path)
    # a host folder bound inside (even one under the host's /tmp) is seen at its own path
    p = if under?(raw, r["rw"] ++ r["nodelete"]), do: raw, else: host_path(r, raw)
    tmp = List.wrap(get_in(r, ["tmp", "host"]))

    case op do
      :read -> not under?(p, r["masked"] || [])
      :write -> under?(p, r["rw"] ++ r["nodelete"] ++ tmp) and not under?(p, r["ro"] || [])
      :delete -> under?(p, r["rw"] ++ tmp) and not under?(p, r["ro"] || [])
    end
  end

  defp under?(p, roots), do: Enum.any?(roots, &(is_binary(&1) and Polianka.Guard.Paths.inside?(p, &1)))

  @doc "Does `child` add nothing over `parent` (paths, network, jobs, commit)?"
  def within?(child, parent), do: widening(child, parent) == []

  @doc "What `child` adds over `parent`, as card lines (empty: within)."
  def widening(child, parent) do
    w = Enum.reject(child["rw"], &covers?(parent, &1, :delete))
    d = Enum.reject(child["nodelete"], &covers?(parent, &1, :write))
    hosts = Enum.reject(child["job_hosts"] || [], &(&1 in (parent["job_hosts"] || [])))

    if(w != [], do: ["writes: #{Enum.join(w, ", ")}"], else: []) ++
      if(d != [], do: ["data: #{Enum.join(d, ", ")}"], else: []) ++
      if(child["commit"] and not parent["commit"], do: ["commits"], else: []) ++
      if(Policy.wider?(child["network"], parent["network"]), do: ["network: #{child["network"]}"], else: []) ++
      if(child["jobs"] and not parent["jobs"], do: ["jobs: on"], else: []) ++
      if(hosts != [], do: ["job hosts: #{Enum.join(hosts, ", ")}"], else: [])
  end

  @doc "One line for prompts and cards."
  def line(r) do
    w = r["rw"] ++ Enum.map(r["nodelete"], &(&1 <> " (no delete)"))

    Enum.join(
      [if(w != [], do: "writes #{Enum.join(w, ", ")}", else: "read-only")] ++
        if(t = tmp_host(r), do: ["/tmp private (#{t})"], else: []) ++
        if(r["commit"], do: ["commits"], else: []) ++
        [network_text(r["network"]), jobs_text(r)] ++
        if((r["masked"] || []) != [], do: ["secrets masked (#{length(r["masked"])})"], else: []) ++
        ["commands outside the sandbox: hub_run_approved", "full record: hub_access"],
      " · "
    )
  end

  # jobs on with no host listed grants no job route: each job asks, so the line must say so
  defp jobs_text(%{"jobs" => true} = r) do
    if List.wrap(r["job_hosts"]) == [], do: "jobs on, no hosts: each job asks", else: "jobs on"
  end

  defp jobs_text(_), do: "jobs off"

  # the sandbox only narrows the network when the egress proxy is on, which it is not in production:
  # a session with "off" or "hub-only" can still reach the model API and the host network, so say so
  defp network_text(n) when n in ["off", "hub-only"], do: "network #{n} (advisory: not blocked by the sandbox)"
  defp network_text(n), do: "network #{n}"

  @doc """
  The routes for what the sandbox cannot do itself: each is a name, what it is for and the exact
  call. A request for something a route covers is answered with the route, not with a card.
  """
  def routes(r) do
    hosts = r["job_hosts"] || []
    w = Polianka.Scheduler.words()

    [
      %{
        "name" => "commands outside the sandbox",
        "for" => w.route_for,
        "call" =>
          "Last resort. Run the command in your sandbox first, and ask for the write or credential you lack with hub_access_request. " <>
            "Use hub_run_approved {argv: #{w.argv_example}, cwd: '/abs/dir'} only for what cannot run in the sandbox; the kind of command is read from argv. " <>
            "Deploys and reloads go through hub_action by name, not here. " <>
            "A sh/bash run stops at its first failing step and reports that step's exit code. " <>
            "Detached or background runs (setsid, nohup, trailing &) are refused: the run's process group is killed when its command returns, so #{w.long_work}. " <>
            "An approved run sends you one result message when it ends (its start shows on its card only). " <>
            "Host commands see /tmp and the session folder as read-only: put logs and deps under the worktree's tmp/ folder (gitignored).",
        "allowed_hosts" => hosts
      }
      | job_watch_route(w)
    ]
  end

  defp job_watch_route(%{watch_route?: false}), do: []

  defp job_watch_route(_) do
    [
      %{
        "name" => "job watch",
        "for" => "checking a running cluster job",
        "call" =>
          "hub_watch {kind: \"job\", jobs: [\"<id>\"], host: \"<login host>\"} (runs hub-side, no access needed)"
      }
    ]
  end

  @doc """
  The one record a session reads (`hub_access`): what it may write, what is read-only or masked,
  its network, and the routes for everything else. Same data the prompt line and the request
  judge use.
  """
  def view(r) do
    %{
      "cwd" => r["cwd"],
      "root" => r["root"],
      "source" => r["source"],
      "writable" =>
        Enum.map(r["rw"] || [], &%{"path" => &1, "delete" => true}) ++
          Enum.map(r["nodelete"] || [], &%{"path" => &1, "delete" => false}),
      "tmp" => tmp_host(r),
      "read_only" => r["ro"] || [],
      "masked" => r["masked"] || [],
      "network" => r["network"],
      "commit" => r["commit"] == true,
      "jobs" => r["jobs"] == true,
      "job_hosts" => r["job_hosts"] || [],
      "routes" => routes(r),
      "line" => line(r)
    }
  end

  # ------------------------------------------------------------------ publish

  @doc """
  Announce a session's record to core as `sandbox.changed` (`effective_access`), through
  `config :polianka, :test_access_announce` (an MFA called with `[type, sid, payload, takeaway]`
  appended; default `Polianka.Edge.Runtime.HostDeps.emit/4`; `false` disables). Never raises.
  """
  def announce(sid, r) when is_binary(sid) and is_map(r) do
    case Polianka.Config.get(:test_access_announce) do
      {m, f, a} ->
        payload = %{
          "node" => sid,
          "state" => "on",
          "profile" => r["profile"],
          "argv_sha" => r["argv_sha"],
          "reason" => "launched",
          "effective_access" => r
        }

        apply(m, f, a ++ ["sandbox.changed", sid, payload, nil])

      _ ->
        :ok
    end
  catch
    _, _ -> :ok
  end

  def announce(_, _), do: :ok

  # ------------------------------------------------------------------ helpers

  defp strkeys(nil), do: %{}
  defp strkeys(m) when is_map(m), do: Map.new(m, fn {k, v} -> {to_string(k), v} end)
  defp strkeys(_), do: %{}

  defp json_safe(m), do: m |> JSON.encode!() |> JSON.decode!()
end
