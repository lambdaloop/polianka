defmodule Polianka.Broker do
  @moduledoc """
  Broker for push, uploads, data deletes and job submission (docs/approvals.md §2). One per edge.

  A session asks to run ONE exact argv outside its kernel sandbox. The broker validates the
  request, then either returns an ask card (`{:ask, spec}`) or, when a standing grant matches,
  runs at once (`{:run, id}`). The run happens inside its own bwrap: `/` read-only, only `cwd`
  and the listed `paths` writable, network on, 10 min timeout, 256 KB output cap, the whole
  process group killed on timeout (via `Polianka.Actions.Runner.default_exec/2`).

  Idempotency: the key is the ask id. Every state change is persisted with
  `Fsync.write_atomic` in `<data>/broker/<id>.json` before anyone is told. A second approve
  never runs again; after a restart a run marked `started` becomes `unknown` and is not re-run.

  Options: `:name`, `:data_dir`, `:deliver` (`fn session, %{id, exit, output_tail, ms} end`),
  `:grants` (`fn session -> [%{class, pattern}] end` or `fn session, topic -> .. end`), `:writable_roots` (list or
  `fn session -> [..] end`), `:timeout_ms` (default 600_000), `:exec` (default Runner exec),
  `:create_grant` (`fn session, %{class, pattern, ttl_ms} end`, called on "topic24"),
  `:emit` (`fn type, map end`: broker.requested / approved / ran / denied, each with `id`),
  `:home` (default `System.user_home!()`, source of `~/.ssh` for publish runs).

  Quiet asks: the card offers "Allow once" (`once`), "Allow for this topic" (`topic24`, until revoked,
  creates a grant via `:create_grant`) and "Deny". Grant patterns are matched against the
  request's grant key (`grant_key/1`): publish = the git remote URL (or repo path), data_delete =
  every path inside the pattern dir, jobs = glob over the shell-joined argv (`*` = any). An
  identical request (same session/topic + class + argv + cwd) while one is asked or running
  attaches to it (`{:attached, id}`): it runs once and every requester is delivered the result.

  data_delete confinement (what bwrap actually enforces): symlinks among `paths` are refused
  (lstat). A listed regular file is removed through its parent directory, so the parent is bound
  rw and every other existing entry in it is re-bound read-only on itself: removing or renaming
  those fails with EBUSY (a mountpoint). Binding the file itself rw would not help, rm would then
  fail on the dir entry. Not enforced: new files may be created in that parent while the run
  lasts, and symlink siblings (bwrap cannot bind a symlink on itself) stay removable.

  Publish runs get `~/.ssh` read-only from the host, a writable temp known_hosts (seeded from
  `~/.ssh/known_hosts`) via `GIT_SSH_COMMAND`, and a private tmpfs `/tmp`.
  """
  use GenServer
  # vsn 2: struct (vsn 1 was a plain map with the same keys)
  @vsn 2

  defmodule State do
    @moduledoc false
    @enforce_keys [:dir]
    defstruct [:dir, :deliver, :grants, :roots, :timeout_ms, :exec, :create_grant, :emit, :home, recs: %{}, tasks: %{}, approving: %{}]
  end

  require Logger
  alias Polianka.Actions.Runner

  @classes ~w(publish data_delete jobs upload)
  @timeout_ms 600_000
  @cap 256 * 1024
  @unknown "state unknown, not re-run"

  # ------------------------------------------------------------------ API

  def start_link(opts),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @doc "Validate a request; `{:ask, spec} | {:run, id} | {:error, reason}`."
  def request(server \\ __MODULE__, session, req),
    do: GenServer.call(server, {:request, session, req}, 5_000)

  @doc "Approve an ask: `{:ok, :running}` while it runs, `{:ok, result}` once done, never a second run."
  def approve(server \\ __MODULE__, id, approver \\ nil, option \\ "once"),
    do: GenServer.call(server, {:approve, id, approver, option}, 5_000)

  @doc "Deny an ask; it never runs."
  def deny(server \\ __MODULE__, id), do: GenServer.call(server, {:deny, id}, 5_000)

  @doc "The persisted record of an id (or nil)."
  def get(server \\ __MODULE__, id), do: GenServer.call(server, {:get, id}, 5_000)

  # ------------------------------------------------------------------ pure helpers

  @doc "Validate and normalize a request. `roots` = the session's writable roots."
  def validate(req, roots) do
    req = string_keys(req)
    argv = req["argv"]
    cwd = req["cwd"]
    class = to_string(req["class"] || "")
    paths = req["paths"] || []

    case problem(argv, cwd, class, paths, roots) do
      nil ->
        {:ok,
         %{
           "argv" => argv,
           "cwd" => real(cwd),
           "class" => class,
           "paths" => Enum.map(paths, &real_parent/1),
           "reason" => to_string(req["reason"] || ""),
           "topic" => req["topic"]
         }}

      msg ->
        {:error, msg}
    end
  end

  defp problem(argv, cwd, class, paths, roots) do
    cond do
      not (is_list(argv) and argv != [] and Enum.all?(argv, &(is_binary(&1) and &1 != ""))) ->
        "argv must be a non-empty list of strings (no shell)"

      class not in @classes ->
        "class must be one of #{Enum.join(@classes, ", ")}"

      not (is_binary(cwd) and abs?(cwd)) ->
        "cwd must be an absolute path"

      # B3: confinement on resolved paths (a symlink in cwd must not redirect the rw bind)
      not Enum.any?(real_roots(roots), &inside?(real(cwd), &1)) ->
        "cwd #{cwd} is outside the session's writable roots"

      not (is_list(paths) and Enum.all?(paths, &(is_binary(&1) and abs?(&1)))) ->
        "paths must be absolute"

      # B2: paths are bound writable, so outside data_delete they must sit in the writable roots
      class != "data_delete" and outside_paths(paths, roots) != [] ->
        "paths outside the session's writable roots: #{Enum.join(outside_paths(paths, roots), ", ")}"

      class == "upload" and upload_dest(argv) == nil ->
        "upload needs a remote destination in argv (host:path, user@host:path or an http(s)/s3/gs/hf url)"

      class == "data_delete" and paths == [] ->
        "data_delete needs the paths it deletes"

      class == "data_delete" and Enum.any?(paths, &symlink?/1) ->
        "data_delete paths must not be symlinks: #{Enum.join(Enum.filter(paths, &symlink?/1), ", ")}"

      class == "data_delete" and outside_targets(argv, cwd, paths) != [] ->
        "rm targets outside paths: #{Enum.join(outside_targets(argv, cwd, paths), ", ")}"

      true ->
        nil
    end
  end

  defp real(p), do: (case Polianka.PathSafe.realpath_loose(Path.expand(p)) do {:ok, r} -> r; :error -> "/nonexistent/\0" end)
  defp outside_paths(paths, roots), do: Enum.reject(paths, fn p -> Enum.any?(real_roots(roots), &inside?(real(p), &1)) end)

  defp real_roots(roots), do: Enum.map(roots, &real/1)
  # data_delete removes the link itself, not its target: resolve the parent, keep the last component
  defp real_parent(p), do: (p = Path.expand(p); if(p == "/", do: "/", else: Path.join(real(Path.dirname(p)), Path.basename(p))))

  defp symlink?(p), do: match?({:ok, %{type: :symlink}}, File.lstat(p))

  # rm targets (non-flag args; everything after `--`) must sit inside one of `paths`.
  defp outside_targets([cmd | args], cwd, paths) do
    if Path.basename(cmd) == "rm" do
      {_, targets} =
        Enum.reduce(args, {false, []}, fn
          "--", {false, acc} -> {true, acc}
          "-" <> _, {false, acc} -> {false, acc}
          a, {d, acc} -> {d, [a | acc]}
        end)

      targets
      |> Enum.reverse()
      |> Enum.reject(fn t -> Enum.any?(paths, &inside?(Path.expand(t, cwd), Path.expand(&1))) end)
    else
      []
    end
  end

  @doc "POSIX shell quoting of an argv, for the card."
  def shell_join(argv), do: Enum.map_join(argv, " ", &quote_arg/1)

  defp quote_arg(a) do
    if a =~ ~r/^[A-Za-z0-9_@%+=:,.\/-]+$/,
      do: a,
      else: "'" <> String.replace(a, "'", ~S('"'"')) <> "'"
  end

  @doc "The card for a validated request."
  def card(id, session, r) do
    body =
      ([
         "Runs once, outside the session sandbox:",
         "",
         "    $ " <> shell_join(r["argv"]),
         "",
         "cwd: #{r["cwd"]}"
       ] ++
         if(r["paths"] == [],
           do: ["paths: (none)"],
           else: ["paths (writable):" | Enum.map(r["paths"], &"  - #{&1}")]
         ) ++
         if(r["reason"] != "", do: ["", "Why: #{r["reason"]}"], else: []))
      |> Enum.join("\n")

    %{
      "id" => id,
      "session" => session,
      "node" => session,
      "topic" => r["topic"],
      "kind" => "question",
      "irreversible_class" => r["class"],
      "takeaway" => trunc("Run `#{shell_join(r["argv"])}`?", 120),
      "body" => body,
      "options" => [
        %{"id" => "topic", "label" => "Allow for this topic (until you revoke it)"},
        %{"id" => "once", "label" => "Allow once"},
        %{"id" => "deny", "label" => "Deny"}
      ],
      "blocking" => true,
      "allow_free_text" => false,
      "auto_assume" => false
    }
  end

  @doc "Does a standing grant cover this request? A publish grant with no pattern covers any publish."
  def granted?(grants, r) do
    line = shell_join(r["argv"])
    key = grant_key(r)

    # B1: a grant is bound to the program as well as the destination (TS): publish covers only
    # `git push` (to the granted remote), data_delete only `rm` of paths inside the granted root,
    # upload only a known transfer tool, jobs only a matching command line; anything else asks
    Enum.any?(grants, fn gr ->
      to_string(gr[:class]) == r["class"] and
        case {r["class"], gr[:pattern]} do
          {"publish", p} when p in [nil, ""] -> git_push?(r["argv"])
          {_, p} when p in [nil, ""] -> false
          {"jobs", p} -> jobs_match?(to_string(p), r["argv"], line)
          {"publish", p} -> git_push?(r["argv"]) and is_binary(key) and glob_match?(to_string(p), key)
          {"data_delete", p} ->
            root = to_string(p)
            rm?(r["argv"]) and r["paths"] != [] and Enum.all?(r["paths"], &inside?(&1, root)) and
              outside_targets(r["argv"], r["cwd"], [root]) == []
          {"upload", p} -> upload_tool?(r["argv"]) and is_binary(key) and glob_match?(to_string(p), key)
          {_, p} -> glob_match?(to_string(p), line)
        end
    end)
  end

  @doc """
  Where a jobs request runs and what it runs: `{host, program}`. `ssh [opts] host cmd ...` (the
  remote command may be one quoted string) is `{host, basename(cmd)}`; anything else is local.
  """
  def jobs_target([c | rest]) do
    if Path.basename(c) == "ssh", do: ssh_target(rest), else: {"local", Path.basename(c)}
  end

  def jobs_target(_), do: {"local", ""}

  @ssh_arg_flags ~w(-o -i -p -l -J -F -E -L -R -D -b -c -m -S -w -B)
  defp ssh_target([f, _ | rest]) when f in @ssh_arg_flags, do: ssh_target(rest)
  defp ssh_target(["-" <> _ | rest]), do: ssh_target(rest)
  defp ssh_target([host | cmd]) do
    host = host |> String.split("@") |> List.last()
    prog = case cmd do
      [first | _] -> first |> String.split(~r/\s+/, trim: true) |> List.first() |> to_string() |> Path.basename()
      [] -> ""
    end
    {host, prog}
  end
  defp ssh_target([]), do: {"", ""}

  # a jobs grant is "host: prog prog ..." (host or program `*` = any); "*" alone is everything.
  # Old topic24 patterns were a glob over the command line: still honoured
  defp jobs_match?("*", _argv, _line), do: true

  defp jobs_match?(p, argv, line) do
    case Regex.run(~r/\A([^\s:]+):\s+(.+)\z/, String.trim(p)) do
      [_, host, progs] ->
        {h, prog} = jobs_target(argv)
        (host == "*" or host == h) and prog != "" and (progs == "*" or prog in String.split(progs, ~r/\s+/, trim: true))

      _ ->
        glob_match?(p, line)
    end
  end

  @upload_tools ~w(scp rsync sftp curl rclone aws gsutil gcloud hf huggingface-cli)
  defp upload_tool?([c | _]), do: Path.basename(c) in @upload_tools
  defp upload_tool?(_), do: false

  defp rm?([c | _]), do: Path.basename(c) == "rm"
  defp rm?(_), do: false

  # `git [-C dir | -c k=v | --flag]... push ...`
  defp git_push?([c | rest]) do
    Path.basename(c) == "git" and git_sub(rest) == "push"
  end
  defp git_push?(_), do: false
  defp git_sub([f, _ | rest]) when f in ["-C", "-c", "--git-dir", "--work-tree"], do: git_sub(rest)
  defp git_sub(["-" <> _ | rest]), do: git_sub(rest)
  defp git_sub([s | _]), do: s
  defp git_sub([]), do: nil

  @doc "The pattern a topic24 grant stores for this request (and is matched against)."
  def grant_key(%{"class" => "publish"} = r), do: remote_url(r["argv"], r["cwd"])
  def grant_key(%{"class" => "data_delete", "paths" => ps}), do: common_parent(ps)
  def grant_key(%{"class" => "jobs"} = r) do
    {host, prog} = jobs_target(r["argv"])
    cond do
      host == "" or prog == "" -> "*"
      # a topic grant for one LSF command covers the host's LSF commands (bsub bjobs bkill bpeek ...)
      prog in ~w(bsub bjobs bkill bpeek bhosts bqueues bacct bmod) -> hd(Polianka.Access.job_patterns(%{"job_hosts" => [host]}))
      true -> "#{host}: #{prog}"
    end
  end
  def grant_key(%{"class" => "upload"} = r), do: upload_dest(r["argv"]) || "*"

  @doc """
  G15 (TS guards upload class): the destination host of an upload argv, or nil. The last
  non-flag argument that names a remote wins: `user@host:path` / `host:path` (scp, rsync),
  a `scheme://host/...` url (curl -T, rclone, aws s3 cp, gsutil), or `hf upload <repo>`.
  """
  def upload_dest(argv) when is_list(argv) do
    args = Enum.reject(argv, &String.starts_with?(&1, "-"))

    hf =
      case args do
        [c, "upload", repo | _] when c in ["hf", "huggingface-cli"] -> "huggingface.co/" <> repo
        _ -> nil
      end

    hf ||
      args
      |> Enum.drop(1)
      |> Enum.reverse()
      |> Enum.find_value(&remote_host/1)
  end

  def upload_dest(_), do: nil

  defp remote_host(a) do
    cond do
      m = Regex.run(~r{^([a-z][a-z0-9+.-]*)://([^/\s]+)}i, a) -> [_, sch, host] = m; String.downcase(sch) <> "://" <> host
      m = Regex.run(~r{^(?:[^@/:\s]+@)?([A-Za-z0-9][A-Za-z0-9.-]*):(?!//)}, a) -> Enum.at(m, 1)
      true -> nil
    end
  end

  defp remote_url(argv, cwd) do
    remote =
      case Enum.drop_while(argv, &(&1 != "push")) do
        ["push" | rest] -> Enum.find(rest, &(not String.starts_with?(&1, "-"))) || "origin"
        _ -> "origin"
      end

    # read-only lookups, bounded (audit R5): a hung git (NFS) costs the broker at most 2x the
    # timeout and falls back to the repo path, never an unbounded stall
    ms = Polianka.Config.get(:broker_git_ms)

    git = fn args ->
      case Polianka.Worktrees.Git.run(cwd, args, timeout: ms) do
        {:ok, o} -> String.trim(o)
        _ -> nil
      end
    end

    if String.contains?(remote, ["/", ":"]),
      do: remote,
      else: git.(["remote", "get-url", remote]) || git.(["rev-parse", "--show-toplevel"]) || cwd
  rescue
    _ -> cwd
  end

  @doc "Deepest directory containing every path (a path's own dir counts if it is a dir)."
  def common_parent(paths) do
    paths
    |> Enum.map(fn p -> if File.dir?(p), do: p, else: Path.dirname(p) end)
    |> Enum.map(&Path.split/1)
    |> Enum.reduce(fn a, b ->
      Enum.zip(a, b) |> Enum.take_while(fn {x, y} -> x == y end) |> Enum.map(&elem(&1, 0))
    end)
    |> Path.join()
  end

  defp glob_match?(pat, s) do
    re = pat |> String.split("*") |> Enum.map_join(".*", &Regex.escape/1)
    Regex.match?(~r/\A#{re}\z/s, s)
  end

  @doc "bwrap argv confining a run: / read-only, cwd + paths writable, siblings of listed files pinned read-only."
  def bwrap_argv(r, extra \\ []) do
    rw = Enum.uniq([r["cwd"] | r["paths"]]) |> Enum.filter(&File.exists?/1)
    files = Enum.filter(r["paths"], &File.regular?/1)

    # a listed file is deleted through its parent dir; bind the parent rw and pin everything else in it
    parents = files |> Enum.map(&Path.dirname/1) |> Enum.uniq()
    dirs = Enum.reject(rw, &(&1 in files))
    binds = Enum.uniq(dirs ++ parents)

    pinned =
      for d <- parents,
          {:ok, es} = File.ls(d),
          e <- es,
          p = Path.join(d, e),
          p not in r["paths"],
          not Enum.any?(binds, &inside?(&1, p)),
          match?({:ok, %{type: t}} when t != :symlink, File.lstat(p)),
          do: p

    ["bwrap", "--die-with-parent", "--ro-bind", "/", "/", "--dev-bind", "/dev", "/dev", "--tmpfs", "/dev/shm", "--proc", "/proc"] ++
      extra ++
      Enum.flat_map(binds, &["--bind", &1, &1]) ++
      Enum.flat_map(pinned, &["--ro-bind", &1, &1]) ++
      ["--chdir", r["cwd"], "--"] ++ r["argv"]
  end

  # ------------------------------------------------------------------ server

  # default callbacks as external captures: a closure kept in state breaks after two hot loads
  @doc false
  def ok2(_, _), do: :ok
  @doc false
  def none1(_), do: []

  @impl true
  def init(opts) do
    dir = Path.join(Keyword.fetch!(opts, :data_dir), "broker")
    File.mkdir_p!(dir)

    st = %State{
      dir: dir,
      deliver: Keyword.get(opts, :deliver, &__MODULE__.ok2/2),
      grants: Keyword.get(opts, :grants, &__MODULE__.none1/1),
      roots: Keyword.get(opts, :writable_roots, []),
      timeout_ms: Keyword.get(opts, :timeout_ms, @timeout_ms),
      exec: Keyword.get(opts, :exec, &Runner.default_exec/2),
      create_grant: Keyword.get(opts, :create_grant, &__MODULE__.ok2/2),
      emit: Keyword.get(opts, :emit, &__MODULE__.ok2/2),
      home: Keyword.get_lazy(opts, :home, &System.user_home!/0),
      recs: %{},
      tasks: %{},
      approving: %{}
    }

    {:ok, recover(st)}
  end

  # A run marked started but never finished: its outcome is unknown and it is never re-run.
  defp recover(st) do
    recs =
      for f <- Polianka.Persist.list(:broker_request, st.dir),
          %{"id" => id} = rec <- [Polianka.Persist.get(:broker_request, f)],
          into: %{},
          do: {id, rec}

    Enum.reduce(recs, %{st | recs: recs}, fn
      {_id, %{"state" => "started"} = rec}, st ->
        rec =
          Map.merge(rec, %{
            "state" => "unknown",
            "result" => %{"exit" => nil, "output_tail" => @unknown, "ms" => nil}
          })

        st = put(st, rec)
        st.deliver.(rec["session"], result(rec))
        st

      _, st ->
        st
    end)
  end

  @impl true
  def handle_call({:request, session, req}, _from, st), do: on_request(st, session, req)

  def handle_call({:approve, id, approver}, from, st), do: on_approve(st, id, approver, "once", from)
  def handle_call({:approve, id, approver, option}, from, st), do: on_approve(st, id, approver, option, from)
  def handle_call({:deny, id}, _from, st), do: on_deny(st, id)
  def handle_call({:get, id}, _from, st), do: {:reply, st.recs[id], st}

  defp on_request(st, session, req) do
    roots = if is_function(st.roots, 1), do: st.roots.(session), else: st.roots

    case validate(req, Enum.map(roots, &Path.expand/1)) do
      {:error, _} = e ->
        {:reply, e, st}

      {:ok, r} ->
        id =
          "br" <>
            (:crypto.strong_rand_bytes(8) |> Base.hex_encode32(case: :lower, padding: false))

        rec = Map.merge(r, %{"id" => id, "session" => session, "created_at" => now()})

        case find_open(st, session, r) do
          nil -> new_request(st, id, session, r, rec)
          open -> attach(st, open)
        end
    end
  end

  defp on_approve(st, id, approver, option, from) do
    case st.recs[id] do
      nil ->
        {:reply, {:error, :not_found}, st}

      %{"state" => "asked"} = rec ->
        if Map.has_key?(st.approving, id) do
          # a second approve while the first is still writing its grant: same answer as a started run
          {:reply, {:ok, :running}, st}
        else
          {:noreply, approve_async(st, from, rec, approver, to_string(option))}
        end

      %{"state" => "started"} ->
        {:reply, {:ok, :running}, st}

      %{"state" => "denied"} ->
        {:reply, {:error, :denied}, st}

      %{"state" => s} = rec ->
        {:reply, {:ok, Map.put(result(rec), :state, s)}, st}
    end
  end

  defp on_deny(%{approving: approving} = st, id) when is_map_key(approving, id),
    do: {:reply, {:error, :approving}, st}

  defp on_deny(st, id) do
    case st.recs[id] do
      %{"state" => "asked"} = rec ->
        st.emit.("broker.denied", %{id: id, session: rec["session"], topic: rec["topic"]})
        rec = Map.merge(rec, %{"state" => "denied", "result" => %{"exit" => nil, "output_tail" => "denied by Lili, not run", "ms" => nil}})
        st = put(st, rec)
        for _ <- 1..(rec["waiters"] || 1), do: st.deliver.(rec["session"], Map.put(result(rec), :denied, true))
        {:reply, :ok, st}

      nil ->
        {:reply, {:error, :not_found}, st}

      %{"state" => s} ->
        {:reply, {:error, {:already, s}}, st}
    end
  end

  defp find_open(st, session, r) do
    Enum.find_value(st.recs, fn {_, rec} ->
      if rec["state"] in ["asked", "started"] and rec["session"] == session and
           rec["topic"] == r["topic"] and rec["class"] == r["class"] and rec["argv"] == r["argv"] and rec["cwd"] == r["cwd"],
         do: rec
    end)
  end

  defp attach(st, rec) do
    rec = Map.update(rec, "waiters", 2, &(&1 + 1))
    st.emit.("broker.requested", %{id: rec["id"], session: rec["session"], topic: rec["topic"], attached: true})
    {:reply, {:attached, rec["id"]}, put(st, rec)}
  end

  defp new_request(st, id, session, r, rec) do
    st.emit.("broker.requested", %{id: id, session: session, topic: r["topic"], class: r["class"], argv: r["argv"]})

    if granted?(grants(st, session, r["topic"]), r) do
      {:reply, {:run, id}, start_run(st, Map.put(rec, "approver", "grant"))}
    else
      spec = card(id, session, r)
      {:reply, {:ask, spec}, put(st, Map.merge(rec, %{"state" => "asked", "ask" => spec}))}
    end
  end

  # `:grants` is `fn session -> .. end` or `fn session, topic -> .. end` (topic24 grants are per topic)
  defp grants(st, session, topic) do
    if is_function(st.grants, 2), do: st.grants.(session, topic), else: st.grants.(session)
  end

  @impl true
  def handle_info({:broker_res, id, res}, st), do: finish(st, id, res)

  def handle_info({:approve_done, id}, st) do
    case Map.pop(st.approving, id) do
      {nil, _} ->
        {:noreply, st}

      {%{from: from, approver: approver}, approving} ->
        GenServer.reply(from, {:ok, :running})
        rec = Map.put(st.recs[id], "approver", approver)
        {:noreply, start_run(%{st | approving: approving}, rec)}
    end
  end

  def handle_info({:DOWN, ref, :process, _, reason}, st) do
    case Enum.find(st.approving, fn {_id, a} -> a.mref == ref end) do
      {id, %{from: from}} when reason != :normal ->
        Logger.error("broker approval of #{id} failed: #{inspect(reason)}")
        GenServer.reply(from, {:error, {:approve_failed, reason}})
        {:noreply, %{st | approving: Map.delete(st.approving, id)}}

      _ ->
        run_down(st, ref, reason)
    end
  end

  def handle_info(_, st), do: {:noreply, st}

  @impl true
  def code_change(_old, st, _extra), do: {:ok, migrate(st)}

  defp migrate(%State{} = st), do: st
  defp migrate(st) when is_map(st), do: struct(State, st)

  # The grant write and the approval event run in a task, so a slow disk never holds up
  # every other session's broker calls. The run starts, and the caller is answered, when
  # the task reports back. The ask stays "asked" until then, so deny is refused meanwhile.
  defp approve_async(st, from, rec, approver, option) do
    id = rec["id"]
    session = rec["session"]
    create_grant = st.create_grant
    emit = st.emit
    parent = self()

    grant =
      if option in ["topic", "topic24"],
        do: %{class: rec["class"], pattern: grant_key(rec), topic: rec["topic"], ask: id, approver: approver}

    {_pid, mref} =
      spawn_monitor(fn ->
        if grant, do: create_grant.(session, grant)

        emit.("broker.approved", %{id: id, session: session, topic: rec["topic"],
                                   approver: approver, option: option, grant: grant})

        send(parent, {:approve_done, id})
      end)

    %{st | approving: Map.put(st.approving, id, %{from: from, approver: approver, mref: mref})}
  end

  defp run_down(st, _ref, :normal), do: {:noreply, st}

  defp run_down(st, ref, reason) do
    case st.tasks[ref] do
      nil ->
        {:noreply, st}

      id ->
        finish(st, id, %{exit: nil, output_tail: "runner crashed: #{inspect(reason)}", ms: nil})
    end
  end

  # ------------------------------------------------------------------ running

  # persisted as started BEFORE the process exists: a crash from here on is "unknown", never a re-run
  defp start_run(st, rec) do
    rec = Map.merge(rec, %{"state" => "started", "started_at" => now()})
    st = put(st, rec)
    exec = st.exec
    timeout = st.timeout_ms
    home = st.home
    parent = self()
    id = rec["id"]

    {_pid, mref} =
      spawn_monitor(fn -> send(parent, {:broker_res, id, run(exec, rec, timeout, home)}) end)

    %{st | tasks: Map.put(st.tasks, mref, id)}
  end

  @doc "Extra bwrap args for a publish run (and the host temp dir to remove afterwards)."
  def publish_sandbox(%{"class" => "publish"}, home) do
    tmp =
      Path.join(
        System.tmp_dir!(),
        "broker-kh-" <> Integer.to_string(System.unique_integer([:positive]))
      )

    File.mkdir_p!(tmp)
    kh = Path.join(tmp, "known_hosts")
    ssh = Path.join(home, ".ssh")
    _ = File.cp(Path.join(ssh, "known_hosts"), kh)
    File.touch!(kh)

    args =
      ["--tmpfs", "/tmp"] ++
        if(File.dir?(ssh), do: ["--ro-bind", ssh, ssh], else: []) ++
        [
          "--bind",
          tmp,
          tmp,
          "--setenv",
          "HOME",
          home,
          "--setenv",
          "GIT_SSH_COMMAND",
          "ssh -o UserKnownHostsFile=#{kh} -o StrictHostKeyChecking=accept-new"
        ]

    {args, tmp}
  end

  def publish_sandbox(_, _), do: {[], nil}

  defp run(exec, rec, timeout, home) do
    t0 = System.monotonic_time(:millisecond)
    {extra, tmp} = publish_sandbox(rec, home)
    Process.put(:broker_out, {0, []})

    sink = &keep_chunk/1

    r =
      exec.(bwrap_argv(rec, extra), %{
        cwd: rec["cwd"],
        timeout_ms: timeout,
        on_output: sink,
        env: nil
      })

    if tmp, do: File.rm_rf(tmp)
    {_, acc} = Process.get(:broker_out)
    out = tail(acc, @cap)

    %{exit: r[:code], output_tail: out_note(out, r, timeout), ms: System.monotonic_time(:millisecond) - t0}
  end

  defp keep_chunk(chunk) do
    {n, acc} = Process.get(:broker_out)
    acc = [chunk | acc]
    n = n + byte_size(chunk)
    # keep the last ~256 KB
    {n, acc} =
      if n > 2 * @cap,
        do:
          (
            b = tail(acc, @cap)
            {byte_size(b), [b]}
          ),
        else: {n, acc}

    Process.put(:broker_out, {n, acc})
  end

  defp out_note(out, r, timeout) do
    cond do
      r[:timed_out] -> out <> "\n[broker: timed out after #{div(timeout, 1000)}s, process group killed]"
      r[:error] -> out <> "\n[broker: #{r.error}]"
      true -> out
    end
  end

  defp tail(acc, cap) do
    b = acc |> Enum.reverse() |> IO.iodata_to_binary()
    if byte_size(b) > cap, do: binary_part(b, byte_size(b) - cap, cap), else: b
  end

  defp finish(st, id, res) do
    st = %{st | tasks: st.tasks |> Enum.reject(fn {_, v} -> v == id end) |> Map.new()}

    case st.recs[id] do
      %{"state" => "started"} = rec ->
        rec =
          Map.merge(rec, %{
            "state" => "done",
            "finished_at" => now(),
            "result" => %{"exit" => res.exit, "output_tail" => res.output_tail, "ms" => res.ms}
          })

        st = put(st, rec)

        st.emit.("broker.ran", %{
          id: id,
          session: rec["session"],
          topic: rec["topic"],
          exit: res.exit,
          ms: res.ms,
          output_sha256:
            :crypto.hash(:sha256, res.output_tail || "") |> Base.encode16(case: :lower)
        })

        for _ <- 1..(rec["waiters"] || 1), do: st.deliver.(rec["session"], result(rec))
        {:noreply, st}

      _ ->
        {:noreply, st}
    end
  end

  # ------------------------------------------------------------------ persistence

  defp put(st, rec) do
    :ok = Polianka.Persist.put(:broker_request, Path.join(st.dir, rec["id"] <> ".json"), rec)
    %{st | recs: Map.put(st.recs, rec["id"], rec)}
  end

  defp result(rec) do
    r = rec["result"] || %{}
    %{id: rec["id"], exit: r["exit"], output_tail: r["output_tail"], ms: r["ms"]}
  end

  # ------------------------------------------------------------------ util

  # requests arrive atom-keyed (Glue) or string-keyed (frames, tests): read one shape
  defp string_keys(m) when is_map(m), do: Map.new(m, fn {k, v} -> {to_string(k), v} end)

  defp abs?(p), do: Path.type(p) == :absolute

  defp inside?(p, root),
    do:
      (
        p = Path.expand(p)
        root = Path.expand(root)
        p == root or String.starts_with?(p, String.trim_trailing(root, "/") <> "/")
      )

  defp trunc(s, n), do: if(String.length(s) > n, do: String.slice(s, 0, n - 1) <> "…", else: s)
  defp now, do: DateTime.utc_now() |> DateTime.to_iso8601()
end
