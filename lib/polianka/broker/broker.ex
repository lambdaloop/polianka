defmodule Polianka.Broker do
  @moduledoc """
  Broker for push, data deletes and job submission (docs/approvals.md §2). One per edge.

  A session asks to run ONE exact argv outside its kernel sandbox. The broker validates the
  request, then either returns an ask card (`{:ask, spec}`) or, when a standing grant matches,
  runs at once (`{:run, id}`). The run happens inside its own bwrap: `/` read-only, only `cwd`
  and the listed `paths` writable, network on, 10 min timeout, 256 KB output cap, the whole
  process group killed on timeout (via `Polianka.Actions.Runner.default_exec/2`).

  Idempotency: the key is the ask id. Every state change is persisted with
  `Fsync.write_atomic` in `<data>/broker/<id>.json` before anyone is told. A second approve
  never runs again; after a restart a run marked `started` becomes `unknown` and is not re-run.

  Options: `:name`, `:data_dir`, `:deliver` (`fn session, %{id, exit, output_tail, ms} end`),
  `:grants` (`fn session -> [%{class, pattern}] end`), `:writable_roots` (list or
  `fn session -> [..] end`), `:timeout_ms` (default 600_000), `:exec` (default Runner exec).
  """
  use GenServer
  @vsn 1

  alias Polianka.EventStore.Fsync
  alias Polianka.Actions.Runner

  @classes ~w(publish data_delete jobs)
  @timeout_ms 600_000
  @cap 256 * 1024
  @unknown "state unknown, not re-run"

  # ------------------------------------------------------------------ API

  def start_link(opts),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @doc "Validate a request; `{:ask, spec} | {:run, id} | {:error, reason}`."
  def request(server \\ __MODULE__, session, req),
    do: GenServer.call(server, {:request, session, req})

  @doc "Approve an ask: `{:ok, :running}` while it runs, `{:ok, result}` once done, never a second run."
  def approve(server \\ __MODULE__, id, approver \\ nil),
    do: GenServer.call(server, {:approve, id, approver})

  @doc "Deny an ask; it never runs."
  def deny(server \\ __MODULE__, id), do: GenServer.call(server, {:deny, id})

  @doc "The persisted record of an id (or nil)."
  def get(server \\ __MODULE__, id), do: GenServer.call(server, {:get, id})

  # ------------------------------------------------------------------ pure helpers

  @doc "Validate and normalize a request. `roots` = the session's writable roots."
  def validate(req, roots) do
    argv = g(req, :argv)
    cwd = g(req, :cwd)
    class = to_string(g(req, :class) || "")
    paths = g(req, :paths) || []

    cond do
      not (is_list(argv) and argv != [] and Enum.all?(argv, &(is_binary(&1) and &1 != ""))) ->
        {:error, "argv must be a non-empty list of strings (no shell)"}

      class not in @classes ->
        {:error, "class must be one of #{Enum.join(@classes, ", ")}"}

      not (is_binary(cwd) and abs?(cwd)) ->
        {:error, "cwd must be an absolute path"}

      not Enum.any?(roots, &inside?(cwd, &1)) ->
        {:error, "cwd #{cwd} is outside the session's writable roots"}

      not (is_list(paths) and Enum.all?(paths, &(is_binary(&1) and abs?(&1)))) ->
        {:error, "paths must be absolute"}

      class == "data_delete" and paths == [] ->
        {:error, "data_delete needs the paths it deletes"}

      class == "data_delete" and outside_targets(argv, cwd, paths) != [] ->
        {:error,
         "rm targets outside paths: #{Enum.join(outside_targets(argv, cwd, paths), ", ")}"}

      true ->
        {:ok,
         %{
           "argv" => argv,
           "cwd" => Path.expand(cwd),
           "class" => class,
           "paths" => Enum.map(paths, &Path.expand/1),
           "reason" => to_string(g(req, :reason) || "")
         }}
    end
  end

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
      "kind" => "question",
      "irreversible_class" => r["class"],
      "takeaway" => trunc("Run `#{shell_join(r["argv"])}`?", 120),
      "body" => body,
      "options" => [
        %{"id" => "allow", "label" => "Allow once"},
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

    Enum.any?(grants, fn gr ->
      to_string(g(gr, :class)) == r["class"] and
        case g(gr, :pattern) do
          p when p in [nil, ""] -> r["class"] == "publish"
          p -> glob_match?(to_string(p), line)
        end
    end)
  end

  defp glob_match?(pat, s) do
    re = pat |> String.split("*") |> Enum.map_join(".*", &Regex.escape/1)
    Regex.match?(~r/\A#{re}\z/s, s)
  end

  @doc "bwrap argv confining a run: / read-only, cwd + paths writable, siblings of listed files pinned read-only."
  def bwrap_argv(r) do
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

    ["bwrap", "--die-with-parent", "--ro-bind", "/", "/", "--dev", "/dev", "--proc", "/proc"] ++
      Enum.flat_map(binds, &["--bind", &1, &1]) ++
      Enum.flat_map(pinned, &["--ro-bind", &1, &1]) ++
      ["--chdir", r["cwd"], "--"] ++ r["argv"]
  end

  # ------------------------------------------------------------------ server

  @impl true
  def init(opts) do
    dir = Path.join(Keyword.fetch!(opts, :data_dir), "broker")
    File.mkdir_p!(dir)

    st = %{
      dir: dir,
      deliver: Keyword.get(opts, :deliver, fn _, _ -> :ok end),
      grants: Keyword.get(opts, :grants, fn _ -> [] end),
      roots: Keyword.get(opts, :writable_roots, []),
      timeout_ms: Keyword.get(opts, :timeout_ms, @timeout_ms),
      exec: Keyword.get(opts, :exec, &Runner.default_exec/2),
      recs: %{},
      tasks: %{}
    }

    {:ok, recover(st)}
  end

  # A run marked started but never finished: its outcome is unknown and it is never re-run.
  defp recover(st) do
    recs =
      for f <- File.ls!(st.dir),
          String.ends_with?(f, ".json"),
          {:ok, b} = File.read(Path.join(st.dir, f)),
          {:ok, rec} = JSON.decode(b),
          into: %{},
          do: {rec["id"], rec}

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
  def handle_call({:request, session, req}, _from, st) do
    roots = if is_function(st.roots, 1), do: st.roots.(session), else: st.roots

    case validate(req, Enum.map(roots, &Path.expand/1)) do
      {:error, _} = e ->
        {:reply, e, st}

      {:ok, r} ->
        id =
          "br" <>
            (:crypto.strong_rand_bytes(8) |> Base.hex_encode32(case: :lower, padding: false))

        rec = Map.merge(r, %{"id" => id, "session" => session, "created_at" => now()})

        if granted?(st.grants.(session), r) do
          {:reply, {:run, id}, start_run(st, Map.put(rec, "approver", "grant"))}
        else
          spec = card(id, session, r)
          {:reply, {:ask, spec}, put(st, Map.merge(rec, %{"state" => "asked", "ask" => spec}))}
        end
    end
  end

  def handle_call({:approve, id, approver}, _from, st) do
    case st.recs[id] do
      nil ->
        {:reply, {:error, :not_found}, st}

      %{"state" => "asked"} = rec ->
        {:reply, {:ok, :running}, start_run(st, Map.put(rec, "approver", approver))}

      %{"state" => "started"} ->
        {:reply, {:ok, :running}, st}

      %{"state" => "denied"} ->
        {:reply, {:error, :denied}, st}

      %{"state" => s} = rec ->
        {:reply, {:ok, Map.put(result(rec), :state, s)}, st}
    end
  end

  def handle_call({:deny, id}, _from, st) do
    case st.recs[id] do
      %{"state" => "asked"} = rec -> {:reply, :ok, put(st, Map.put(rec, "state", "denied"))}
      nil -> {:reply, {:error, :not_found}, st}
      %{"state" => s} -> {:reply, {:error, {:already, s}}, st}
    end
  end

  def handle_call({:get, id}, _from, st), do: {:reply, st.recs[id], st}

  @impl true
  def handle_info({:broker_res, id, res}, st), do: finish(st, id, res)

  def handle_info({:DOWN, _ref, :process, _, :normal}, st), do: {:noreply, st}

  def handle_info({:DOWN, ref, :process, _, reason}, st) do
    case st.tasks[ref] do
      nil ->
        {:noreply, st}

      id ->
        finish(st, id, %{exit: nil, output_tail: "runner crashed: #{inspect(reason)}", ms: nil})
    end
  end

  def handle_info(_, st), do: {:noreply, st}

  @impl true
  def code_change(_old, st, _extra), do: {:ok, st}

  # ------------------------------------------------------------------ running

  # persisted as started BEFORE the process exists: a crash from here on is "unknown", never a re-run
  defp start_run(st, rec) do
    rec = Map.merge(rec, %{"state" => "started", "started_at" => now()})
    st = put(st, rec)
    exec = st.exec
    timeout = st.timeout_ms
    parent = self()
    id = rec["id"]

    {_pid, mref} =
      spawn_monitor(fn -> send(parent, {:broker_res, id, run(exec, rec, timeout)}) end)

    %{st | tasks: Map.put(st.tasks, mref, id)}
  end

  defp run(exec, rec, timeout) do
    t0 = System.monotonic_time(:millisecond)
    Process.put(:broker_out, {0, []})

    sink = fn chunk ->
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

    r = exec.(bwrap_argv(rec), %{cwd: rec["cwd"], timeout_ms: timeout, on_output: sink, env: nil})
    {_, acc} = Process.get(:broker_out)
    out = tail(acc, @cap)

    out =
      cond do
        r[:timed_out] ->
          out <> "\n[broker: timed out after #{div(timeout, 1000)}s, process group killed]"

        r[:error] ->
          out <> "\n[broker: #{r.error}]"

        true ->
          out
      end

    %{exit: r[:code], output_tail: out, ms: System.monotonic_time(:millisecond) - t0}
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
        st.deliver.(rec["session"], result(rec))
        {:noreply, st}

      _ ->
        {:noreply, st}
    end
  end

  # ------------------------------------------------------------------ persistence

  defp put(st, rec) do
    :ok = Fsync.write_atomic(Path.join(st.dir, rec["id"] <> ".json"), JSON.encode!(rec))
    %{st | recs: Map.put(st.recs, rec["id"], rec)}
  end

  defp result(rec) do
    r = rec["result"] || %{}
    %{id: rec["id"], exit: r["exit"], output_tail: r["output_tail"], ms: r["ms"]}
  end

  # ------------------------------------------------------------------ util

  defp g(m, k) when is_map(m), do: Map.get(m, k, Map.get(m, to_string(k)))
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
