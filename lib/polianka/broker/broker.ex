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

  data_delete confinement (what bwrap actually enforces): a symlink among `paths` is removed as
  itself (lstat), its target is never touched. A listed regular file is removed through its
  parent directory, so the parent is bound rw and every other existing entry in it is re-bound
  read-only on itself: removing or renaming those fails with EBUSY (a mountpoint). Binding the
  file itself rw would not help, rm would then fail on the dir entry. Not enforced: new files may
  be created in that parent while the run lasts, and symlink siblings (bwrap cannot bind a
  symlink on itself) stay removable.

  Publish runs get `~/.ssh` read-only from the host, a writable temp known_hosts (seeded from
  `~/.ssh/known_hosts`) via `GIT_SSH_COMMAND`, and a private tmpfs `/tmp`.
  """
  use GenServer
  # vsn 2: struct (vsn 1 was a plain map with the same keys)
  @vsn 3

  defmodule State do
    @moduledoc false
    @enforce_keys [:dir]
    defstruct [
      :dir,
      :deliver,
      :grants,
      :roots,
      :timeout_ms,
      :exec,
      :create_grant,
      :emit,
      :home,
      :started,
      recs: %{},
      tasks: %{},
      approving: %{}
    ]
  end

  require Logger
  alias Polianka.Actions.Runner
  alias Polianka.Broker.Audit
  alias Polianka.Broker.AutoRun
  alias Polianka.Broker.Capture
  alias Polianka.Broker.Check
  alias Polianka.Broker.Confine
  alias Polianka.Broker.Creds
  alias Polianka.Broker.DeleteAudit
  alias Polianka.Broker.GrantArgs
  alias Polianka.Broker.JobKill
  alias Polianka.Broker.Land
  alias Polianka.Broker.Preview
  alias Polianka.Broker.RemoteCommand
  alias Polianka.Broker.Safeguard
  alias Polianka.Broker.ShellRun

  @timeout_ms 600_000
  @request_ms 60_000
  @unknown "state unknown, not re-run"
  @settled_states ["done", "denied", "unknown"]
  @settled_keep_days 7

  # ------------------------------------------------------------------ API

  def start_link(opts),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @doc "How long `request/3` waits for the broker's answer (path checks can be slow on a loaded NFS)."
  def request_ms, do: @request_ms

  @doc "Validate a request; `{:ask, spec} | {:run, id} | {:error, reason}`."
  def request(server \\ __MODULE__, session, req), do: request(server, session, req, @request_ms)

  def request(server, session, req, timeout),
    do: GenServer.call(server, {:request, session, req}, timeout)

  @doc "Approve an ask: `{:ok, :running}` while it runs, `{:ok, result}` once done, never a second run."
  def approve(server \\ __MODULE__, id, approver \\ nil, option \\ "once"),
    do: GenServer.call(server, {:approve, id, approver, option}, 5_000)

  @doc "Deny an ask; it never runs."
  def deny(server \\ __MODULE__, id, approver \\ nil), do: GenServer.call(server, {:deny, id, approver}, 5_000)

  @doc "The persisted record of an id (or nil)."
  def get(server \\ __MODULE__, id), do: GenServer.call(server, {:get, id}, 5_000)

  @doc """
  Requests of a `{:session, id}` or `{:topic, id}` that submitted cluster jobs: their records carry
  job_ids, and jobs_ended once the jobs are over.
  """
  def jobs(server \\ __MODULE__, {kind, id}) when kind in [:session, :topic],
    do: GenServer.call(server, {:jobs, kind, id}, 5_000)

  @doc "Record that the jobs of request `id` are over (finished or killed)."
  def jobs_ended(server \\ __MODULE__, id), do: GenServer.call(server, {:jobs_ended, id}, 5_000)

  # ------------------------------------------------------------------ pure helpers

  @doc "Validate and normalize a request. `roots` = the session's writable roots."
  defdelegate validate(req, roots), to: Check

  @doc "POSIX shell quoting of an argv, for the card."
  def shell_join(argv), do: Enum.map_join(argv, " ", &quote_arg/1)

  defp quote_arg(a) do
    if a =~ ~r/^[A-Za-z0-9_@%+=:,.\/-]+$/,
      do: a,
      else: "'" <> String.replace(a, "'", ~S('"'"')) <> "'"
  end

  @doc "The card for a validated request."
  def card(id, session, r) do
    # the card shows the command with URL credentials and auth headers hidden; the run keeps the real argv
    shown = shell_join(Creds.redact_argv(r["argv"]))

    body =
      ([
         "Runs once, outside the session sandbox:",
         "",
         "    $ " <> shown,
         "",
         "cwd: #{r["cwd"]}"
       ] ++
         if(r["paths"] == [],
           do: ["paths: (none)"],
           else: ["paths (writable):" | Enum.map(r["paths"], &"  - #{&1}")]
         ) ++
         if(r["reason"] != "", do: ["", "Why: #{r["reason"]}"], else: []) ++ Preview.lines(r))
      |> Enum.join("\n")

    %{
      "id" => id,
      "session" => session,
      "node" => session,
      "topic" => r["topic"],
      "kind" => "question",
      "irreversible_class" => r["class"],
      "takeaway" => trunc("Run `#{shown}`?", 120),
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

  @doc """
  Does a standing grant cover this request? A publish grant with no pattern covers any publish. A read-only
  request (git fetch|ls-remote|clone, gh views and lists, hf download, bjobs-like queries) needs no grant.
  """
  def granted?(grants, r0) do
    r = unwrap_req(r0)

    read_only?(r) or any_grant?(grants, r)
  end

  defp any_grant?(grants, r) do
    line = shell_join(r["argv"])
    key = grant_key(r)

    # B1: a grant is bound to the program as well as the destination (TS): publish covers only
    # `git push` (to the granted remote), data_delete only `rm` of paths inside the granted root,
    # upload only a known transfer tool, jobs only a matching command line; anything else asks
    Enum.any?(grants, fn gr ->
      to_string(gr[:class]) == r["class"] and covers?(r["class"], gr[:pattern], r, line, key)
    end)
  end

  defp covers?("publish", p, r, _, _) when p in [nil, ""], do: push_ok?(r["argv"])
  defp covers?(_, p, _, _, _) when p in [nil, ""], do: false
  defp covers?("jobs", p, r, line, _), do: jobs_match?(to_string(p), r["argv"], line)
  defp covers?("publish", p, r, _, key), do: push_ok?(r["argv"]) and remote_match?(p, key)

  defp covers?("data_delete", p, r, _, _) do
    root = to_string(p)

    rm?(r["argv"]) and r["paths"] != [] and Enum.all?(r["paths"], &inside?(&1, root)) and
      Check.outside_targets(r["argv"], r["cwd"], [root]) == []
  end

  defp covers?("upload", p, r, _, key), do: upload_ok?(r["argv"]) and dest_match?(p, key)
  defp covers?(_, p, _, line, _), do: glob_match?(to_string(p), line)

  defp push_ok?(argv), do: (git_push?(argv) and GrantArgs.push_safe?(argv)) or Polianka.Broker.Gh.write?(argv)
  defp upload_ok?(argv), do: upload_tool?(argv) and GrantArgs.upload_safe?(argv)

  # a git remote in any spelling (https or ssh, with or without user, token or `.git`) is the same remote
  defp remote_match?(pattern, key) do
    is_binary(key) and glob_match?(Creds.canon_remote(to_string(pattern)), Creds.canon_remote(key))
  end

  # an upload grant names a host, or a host and a path prefix (`huggingface.co/ai-hhmi` covers its repos)
  defp dest_match?(pattern, key) do
    pattern = Creds.strip(to_string(pattern))

    is_binary(key) and
      (glob_match?(pattern, key) or (not String.contains?(pattern, "*") and String.starts_with?(key, pattern <> "/")))
  end

  @jobs_read ~w(bjobs bpeek bqueues bacct bhosts squeue)

  defp read_only?(r), do: GrantArgs.read_only?(r["argv"]) or jobs_read?(r["argv"])

  defp jobs_read?(argv) do
    {host, prog} = jobs_target(argv)
    host != "" and prog in @jobs_read and RemoteCommand.safe?(argv)
  end

  @doc """
  Where a jobs request runs and what it runs: `{host, program}`. `ssh [opts] host cmd ...` (the
  remote command may be one quoted string) is `{host, basename(cmd)}`; anything else is local.
  """
  def jobs_target([c | rest]) do
    if RemoteCommand.ssh?(c), do: ssh_target(rest), else: {"local", prog_name(c)}
  end

  def jobs_target(_), do: {"local", ""}

  @ssh_arg_flags RemoteCommand.arg_flags()
  defp ssh_target([f, _ | rest]) when f in @ssh_arg_flags, do: ssh_target(rest)
  defp ssh_target(["-" <> _ | rest]), do: ssh_target(rest)

  # ssh reads more options after the host while the next word starts with "-": no program is named then
  defp ssh_target([host, "-" <> _ | _]), do: {host |> String.split("@") |> List.last(), ""}

  defp ssh_target([]), do: {"", ""}
  defp ssh_target([host | cmd]), do: {host |> String.split("@") |> List.last(), remote_prog(cmd)}

  # the program the remote shell runs: wrappers (`env X=1`, `nohup`, `sh -c '..'`) are looked through
  defp remote_prog([]), do: ""

  defp remote_prog(cmd) do
    words =
      case cmd do
        [one] ->
          case RemoteCommand.plain_words(one) do
            {:ok, ws} -> ws
            :error -> String.split(one, ~r/\s+/, trim: true)
          end

        many ->
          many
      end

    case GrantArgs.unwrap(words) do
      [first | _] -> first |> String.split(~r/\s+/, trim: true) |> List.first() |> to_string() |> prog_name()
      [] -> ""
    end
  end

  # the program a grant names: a bare name, or a system-dir path reduced to its name. Any other path
  # stays whole, so a script the agent wrote (`/some/agent/dir/bsub`) never matches the grant "bsub"
  defp prog_name(c), do: RemoteCommand.prog_name(c)

  # a jobs grant is "host: prog prog ..." (host or program `*` = any); "*" alone is everything.
  # Old topic24 patterns were a glob over the command line: still honoured
  # the scheduler family is one capability per host: a grant naming any of them covers all of them there.
  # A shell or wrapper program is never covered by a program list: it can run anything.
  @jobs_family ~w(bsub bjobs bkill bpeek bhosts bqueues bacct bmod sbatch squeue scancel)
  @jobs_wrappers ~w(sh bash dash zsh ksh csh tcsh env nohup time exec xargs eval)

  defp prog_granted?(progs, prog) do
    listed = String.split(progs, ~r/\s+/, trim: true)

    progs == "*" or
      (prog not in @jobs_wrappers and
         (prog in listed or (prog in @jobs_family and Enum.any?(listed, &(&1 in @jobs_family)))))
  end

  defp jobs_match?("*", _argv, _line), do: true

  defp jobs_match?(p, argv, line) do
    case Regex.run(~r/\A([^\s:]+):\s+(.+)\z/, String.trim(p)) do
      [_, host, progs] ->
        {h, prog} = jobs_target(argv)

        (host == "*" or host == h) and prog != "" and prog_granted?(progs, prog) and RemoteCommand.safe?(argv)

      _ ->
        glob_match?(p, line) and RemoteCommand.safe?(argv)
    end
  end

  defdelegate upload_tool?(argv), to: GrantArgs

  defp rm?([c | _]), do: Path.basename(c) == "rm"
  defp rm?(_), do: false

  defdelegate git_push?(argv), to: GrantArgs

  @doc "The pattern a topic24 grant stores for this request (and is matched against)."
  def grant_key(r), do: key(unwrap_req(r))

  # the argv a grant judges: a plain `sh -c "<command>"` is its command's words (GrantArgs.unwrap)
  defp unwrap_req(%{"argv" => argv} = r) when is_list(argv), do: Map.put(r, "argv", GrantArgs.unwrap(argv))
  defp unwrap_req(r), do: r

  defp key(%{"class" => "publish"} = r), do: Polianka.Broker.Remote.remote_url(r["argv"], r["cwd"])
  defp key(%{"class" => "data_delete", "paths" => ps}), do: common_parent(ps)

  defp key(%{"class" => "jobs"} = r) do
    {host, prog} = jobs_target(r["argv"])

    cond do
      host == "" or prog == "" ->
        "*"

      # a topic grant for one scheduler command covers the host's scheduler commands (bsub bjobs sbatch squeue ...)
      prog in @jobs_family ->
        hd(Polianka.Access.job_patterns(%{"job_hosts" => [host]}))

      true ->
        "#{host}: #{prog}"
    end
  end

  defp key(%{"class" => "upload"} = r), do: upload_dest(r["argv"]) || "*"

  defdelegate upload_dest(argv), to: Polianka.Broker.Remote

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
      started: Keyword.get(opts, :started, &__MODULE__.ok2/2),
      home: Keyword.get_lazy(opts, :home, &System.user_home!/0),
      recs: %{},
      tasks: %{},
      approving: %{}
    }

    # the group-home discovery runs here, at start, not inside the first request's check
    Polianka.Broker.Masks.warm()
    {:ok, recover(st)}
  end

  # A run marked started but never finished: its outcome is unknown and it is never re-run.
  defp recover(st) do
    recs =
      for f <- Polianka.Persist.list(:broker_request, st.dir),
          %{"id" => id} = rec <- [Polianka.Persist.get(:broker_request, f)],
          rec = prune_settled(f, rec),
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

      # a failed own-branch land still waiting for its session after a restart: the nudge timer starts again
      {_id, %{"land" => %{"state" => "failed"} = land} = rec}, st ->
        if land["nudged"] != true,
          do: Process.send_after(self(), {:land_nudge, rec["id"]}, Polianka.Config.get(:land_nudge_ms))

        st

      _, st ->
        st
    end)
  end

  # The writable roots and the path checks (a realpath per path component, often on NFS) took
  # 10-18 s under load, inside this one process: every other call and every finished run waited
  # behind them. They run in a process of their own; the caller is answered when it reports back.
  @impl true
  def handle_call({:request, session, req}, from, st) do
    case Polianka.Bg.start("broker request check", {Check, :check, [self(), from, st.roots, session, req]}) do
      {:ok, _} -> {:noreply, st}
      other -> {:reply, {:error, "could not start the request check: #{inspect(other)}"}, st}
    end
  end

  def handle_call({:approve, id, approver}, from, st), do: on_approve(st, id, approver, "once", from)
  def handle_call({:approve, id, approver, option}, from, st), do: on_approve(st, id, approver, option, from)
  def handle_call({:deny, id, approver}, _from, st), do: on_deny(st, id, approver)
  def handle_call({:get, id}, _from, st), do: {:reply, st.recs[id], st}

  def handle_call({:jobs, kind, id}, _from, st) do
    key = if kind == :session, do: "session", else: "topic"
    open = for {_, %{"job_ids" => [_ | _]} = rec} <- st.recs, rec[key] == id, do: rec
    {:reply, open, st}
  end

  def handle_call({:jobs_ended, id}, _from, st) do
    case st.recs[id] do
      nil -> {:reply, :ok, st}
      rec -> {:reply, :ok, put(st, Map.put(rec, "jobs_ended", true))}
    end
  end

  defp on_checked(st, session, checked) do
    case checked do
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

  defp on_deny(%{approving: approving} = st, id, _approver) when is_map_key(approving, id),
    do: {:reply, {:error, :approving}, st}

  defp on_deny(st, id, approver) do
    case st.recs[id] do
      %{"state" => "asked"} = rec ->
        st.emit.("broker.denied", %{id: id, session: rec["session"], topic: rec["topic"]})
        emit_delegated(st, Map.put(rec, "approver", approver || "unknown"), "denied")

        rec =
          Map.merge(rec, %{
            "state" => "denied",
            "result" => %{"exit" => nil, "output_tail" => "denied, not run", "ms" => nil}
          })

        st = put(st, rec)
        denied = Map.put(result(rec), :denied, true)
        for _ <- 1..(rec["waiters"] || 1), do: st.deliver.(rec["session"], denied)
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
           rec["topic"] == r["topic"] and rec["class"] == r["class"] and rec["argv"] == r["argv"] and
           rec["cwd"] == r["cwd"] and rec["paths"] == r["paths"],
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

    cond do
      granted?(grants(st, session, r["topic"]), r) ->
        {:reply, {:run, id}, start_run(st, Map.put(rec, "approver", "grant"))}

      # regenerable places are deleted at once, no card (the audit row still records it)
      r["regenerable"] ->
        {:reply, {:run, id}, start_run(st, Map.put(rec, "approver", "auto: regenerable"))}

      bound = AutoRun.bound(r, session) ->
        {:reply, {:run, id}, start_run(st, AutoRun.mark(rec, bound))}

      true ->
        spec = card(id, session, r)
        {:reply, {:ask, spec}, put(st, Map.merge(rec, %{"state" => "asked", "ask" => spec}))}
    end
  end

  defp emit_delegated(st, rec, outcome, res \\ %{}) do
    if payload = Audit.delegated(rec, outcome, res), do: st.emit.("approval.delegated", payload)
  end

  # `:grants` is `fn session -> .. end` or `fn session, topic -> .. end` (topic24 grants are per topic)
  defp grants(st, session, topic) do
    if is_function(st.grants, 2), do: st.grants.(session, topic), else: st.grants.(session)
  end

  @impl true
  def handle_info({:broker_res, id, res}, st), do: finish(st, id, res)

  def handle_info({:checked, from, session, checked}, st) do
    {:reply, reply, st} = on_checked(st, session, checked)
    GenServer.reply(from, reply)
    {:noreply, st}
  end

  def handle_info({:approve_done, id}, st) do
    case Map.pop(st.approving, id) do
      {nil, _} ->
        {:noreply, st}

      {%{from: from, approver: approver} = waiting, approving} ->
        GenServer.reply(from, {:ok, :running})

        rec =
          st.recs[id]
          |> Map.put("approver", approver)
          |> Map.put("lift_masks", Map.get(waiting, :lift, false))

        st = start_run(%{st | approving: approving}, rec)
        st.started.(rec["session"], %{"id" => id, "started_at" => st.recs[id]["started_at"], "approver" => approver})
        {:noreply, st}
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

  def handle_info({:land_nudge, id}, st) do
    case st.recs[id] do
      %{} = rec ->
        if Land.unresolved?(rec),
          do:
            {:noreply,
             nudge(
               st,
               rec,
               "is still not on main #{div(Polianka.Config.get(:land_nudge_ms), 60_000)} min after the session was told"
             )},
          else: {:noreply, st}

      _ ->
        {:noreply, st}
    end
  end

  def handle_info(_, st), do: {:noreply, st}

  @impl true
  def code_change(_old, st, _extra), do: {:ok, migrate(st)}

  # a state from before `:started` existed (vsn 2) gets the default; the other keys are unchanged
  defp migrate(%State{} = st), do: Map.put_new(st, :started, &__MODULE__.ok2/2)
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

        emit.("broker.approved", %{
          id: id,
          session: session,
          topic: rec["topic"],
          approver: approver,
          option: option,
          grant: grant
        })

        send(parent, {:approve_done, id})
      end)

    %{
      st
      | approving: Map.put(st.approving, id, %{from: from, approver: approver, mref: mref, lift: option == "once_lift"})
    }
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
    land = land_ctx(st, exec, timeout)

    {_pid, mref} =
      spawn_monitor(fn -> send(parent, {:broker_res, id, run(exec, rec, timeout, home, land)}) end)

    %{st | tasks: Map.put(st.tasks, mref, id)}
  end

  # what `Land` needs around an own-branch merge: the event sink, the sandboxed runner and the switches
  defp land_ctx(st, exec, timeout) do
    sh = fn argv, cwd, paths, tmo ->
      Capture.start()

      r =
        exec.(Confine.bwrap_argv(%{"argv" => argv, "cwd" => cwd, "paths" => paths, "class" => nil}), %{
          cwd: cwd,
          timeout_ms: tmo,
          on_output: &Capture.keep/1,
          env: nil
        })

      {r[:code], Capture.output(r, tmo)}
    end

    %{
      emit: st.emit,
      sh: sh,
      auto: Polianka.Config.get(:land_auto_restamp) != false,
      gate_ms: Polianka.Config.get(:land_gate_ms),
      merge_ms: timeout
    }
  end

  defp run(exec, rec, timeout, home, land) do
    if Land.own_merge?(rec), do: Land.started(rec, land)
    t0 = System.monotonic_time(:millisecond)
    {extra, tmp} = Confine.publish_sandbox(rec, home)
    deleted = if rec["class"] == "data_delete", do: DeleteAudit.measure(rec["paths"])
    safeguard = Safeguard.before(rec)
    Capture.start()

    sink = &Capture.keep/1
    # the run's shell steps stop at the first failure; the requested argv (stored, shown, matched) is unchanged
    argv = ShellRun.strict(rec["argv"])

    r =
      if safeguard["error"] do
        %{error: "not run, " <> safeguard["error"]}
      else
        exec.(Confine.bwrap_argv(Map.put(rec, "argv", argv), extra), %{
          cwd: rec["cwd"],
          timeout_ms: timeout,
          on_output: sink,
          env: nil
        })
      end

    if tmp, do: File.rm_rf(tmp)

    %{
      exit: r[:code],
      output_tail: Capture.output(r, timeout) <> ShellRun.stop_note(argv, r[:code]),
      ms: System.monotonic_time(:millisecond) - t0
    }
    |> then(&if deleted, do: Map.put(&1, :deleted, deleted), else: &1)
    |> Map.put(:safeguard, safeguard)
    |> then(&if(Land.own_merge?(rec), do: Land.settle(rec, &1, land), else: &1))
  end

  defp finish(st, id, res) do
    st = %{st | tasks: st.tasks |> Enum.reject(fn {_, v} -> v == id end) |> Map.new()}

    case st.recs[id] do
      %{"state" => "started"} = rec ->
        rec =
          Map.merge(rec, %{
            "state" => "done",
            "finished_at" => now(),
            "safeguard" => res[:safeguard] || %{},
            "job_ids" => if(res.exit == 0, do: JobKill.job_ids(res.output_tail), else: []),
            "result" => %{"exit" => res.exit, "output_tail" => res.output_tail, "ms" => res.ms}
          })
          |> land_fields(res)

        st = put(st, rec)

        st.emit.("broker.ran", Audit.ran_payload(id, rec, res))
        emit_delegated(st, rec, "ran", res)

        for _ <- 1..(rec["waiters"] || 1), do: st.deliver.(rec["session"], result(rec))
        {:noreply, follow_land(st, rec)}

      _ ->
        {:noreply, st}
    end
  end

  # A finished request (done, denied, unknown) is kept `@settled_keep_days` for a retried id, then its row
  # is deleted (rows used to pile up for good). A finished row from before `settled_at` existed is stamped now.
  @doc false
  def prune_settled(file, %{"state" => s} = rec) when s in @settled_states do
    case rec["settled_at"] do
      at when is_binary(at) ->
        with {:ok, t, _} <- DateTime.from_iso8601(at),
             true <- DateTime.diff(DateTime.utc_now(), t, :day) >= @settled_keep_days do
          Polianka.Persist.delete(:broker_request, file)
          nil
        else
          _ -> rec
        end

      _ ->
        rec = Map.put(rec, "settled_at", now())
        _ = Polianka.Persist.put(:broker_request, file, rec)
        rec
    end
  end

  def prune_settled(_file, rec), do: rec

  # ------------------------------------------------------------------ persistence

  defp put(st, rec) do
    rec = if rec["state"] in @settled_states, do: Map.put_new(rec, "settled_at", now()), else: rec

    # a lost row is logged, never a crash: the request keeps running and its answer is delivered from memory
    case Polianka.Persist.put(:broker_request, Path.join(st.dir, rec["id"] <> ".json"), rec) do
      :ok -> :ok
      {:error, e} -> Logger.error("broker request #{rec["id"]}: state write failed: #{inspect(e)}")
    end

    Polianka.Broker.RunRow.emit(rec, st.emit, now())
    %{st | recs: Map.put(st.recs, rec["id"], rec)}
  end

  defp result(rec) do
    r = rec["result"] || %{}
    base = %{id: rec["id"], exit: r["exit"], output_tail: r["output_tail"], ms: r["ms"]}
    if is_binary(r["text"]), do: Map.put(base, :text, r["text"]), else: base
  end

  # ------------------------------------------------------------------ own-branch land follow-up

  # `Land.settle` found main had moved (or git refused): its message and state ride on the record
  defp land_fields(rec, %{land: land} = res) when is_map(land) do
    rec = Map.put(rec, "land", land)
    if is_binary(res[:text]), do: put_in(rec, ["result", "text"], res.text), else: rec
  end

  defp land_fields(rec, _res), do: rec

  # level 3: a failed land the session does not act on within the nudge time, or that fails again and again,
  # wakes the manager once. Level 2 (the session's one message) already went out in `finish`.
  defp follow_land(st, %{"land" => %{"state" => "failed"}} = rec) do
    if Land.failures(st.recs, rec) >= Land.stuck_after() do
      nudge(st, rec, "failed #{Land.stuck_after()} times in a row")
    else
      Process.send_after(self(), {:land_nudge, rec["id"]}, Polianka.Config.get(:land_nudge_ms))
      st
    end
  end

  defp follow_land(st, _rec), do: st

  defp nudge(st, rec, why) do
    Land.stuck_event(rec, why, %{emit: st.emit})
    put(st, put_in(rec, ["land", "nudged"], true))
  end

  # ------------------------------------------------------------------ util

  defp inside?(p, root), do: Check.inside?(p, root)

  defp trunc(s, n), do: if(String.length(s) > n, do: String.slice(s, 0, n - 1) <> "…", else: s)
  defp now, do: DateTime.utc_now() |> DateTime.to_iso8601()
end
