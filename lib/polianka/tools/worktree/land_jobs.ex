defmodule Polianka.Tools.Worktree.LandJobs do
  @moduledoc """
  The durable record of each land, so that its result survives a hub restart.

  One JSON file per land: `<data_dir>/land-jobs/<topic>/<id>.json`. A write goes to a tmp file that is renamed over
  the old record, so a crash leaves the previous record and never a partial one. A record names the boot and the
  process running the land. `recover/1` ends the records whose process is gone (a hub restart, or a kill): `landed`
  when the land's tip is in main and its tree is removed (the last step of a land), else `interrupted`. Nothing is
  retried by itself. A result is delivered by its wake; when that fails it stays undelivered and `pending/2` shows it at
  the session's next hub_worktree call.

  Gate output goes to `<data_dir>/land-gate/<topic>/<id>-a<attempt>.log` (kept 14 days); the record and the error name it.
  """

  alias Polianka.Tools.Worktree.Util
  alias Polianka.Worktrees.Git

  @terminal ["landed", "failed", "interrupted"]
  @keep_records_ms 7 * 86_400_000
  @keep_gate_ms 14 * 86_400_000

  # ------------------------------------------------------------------ paths and boot

  @doc false
  def dir(topic), do: Path.join([data_root(), "land-jobs", topic])

  @doc false
  def gate_log(topic, id, attempt), do: Path.join([data_root(), "land-gate", topic, "#{id}-a#{attempt}.log"])

  defp data_root, do: Polianka.Config.get(:data_dir) || Path.join(System.tmp_dir!(), "polianka")

  # one id per VM: a hub restart is a new VM, a hot load keeps it (and its lands keep running)
  defp boot do
    case :persistent_term.get({__MODULE__, :boot}, nil) do
      nil ->
        id = Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)
        :persistent_term.put({__MODULE__, :boot}, id)
        id

      id ->
        id
    end
  end

  # ------------------------------------------------------------------ writes

  @doc """
  Queues a land and writes its record before the land waits for the lock. The record becomes the calling process's
  current job, so the result of that tool call is delivered under it (see `take_current/0`).
  """
  def queue(topic, attrs) do
    id = "l_" <> Base.encode16(:crypto.strong_rand_bytes(5), case: :lower)
    prune(topic)

    rec =
      Map.merge(
        %{
          "id" => id,
          "topic" => topic,
          "state" => "queued",
          "stage" => "queued",
          "attempt" => 0,
          "boot" => boot(),
          "pid" => pid_string(self()),
          "queued_at" => now(),
          "started_at" => nil,
          "finished_at" => nil,
          "tip" => nil,
          "code" => nil,
          "text" => nil,
          "main_sha" => nil,
          "gate_log" => nil,
          "delivered" => false
        },
        attrs
      )

    put(rec)
    Process.put({__MODULE__, :current}, {topic, id})
    rec
  end

  @doc """
  The land is running attempt `attempt` (0 first) at `stage` (`check`, or `merge` for a land with no check): its gate
  output goes to the record's log.
  """
  def running(rec, attempt, stage \\ "check") do
    update(rec, fn r ->
      Map.merge(r, %{
        "state" => "running",
        "stage" => stage,
        "attempt" => attempt,
        "started_at" => now(),
        "pid" => pid_string(self()),
        "boot" => boot(),
        "gate_log" => gate_log(r["topic"], r["id"], attempt)
      })
    end)
  end

  @doc "The branch tip the land is about to move main to (after its rebase): recovery checks it against main."
  def set_tip(rec, tip), do: update(rec, &Map.put(&1, "tip", tip))

  @doc "The land ended: `state` is `landed` or `failed`, with `attrs` (text, code, main_sha)."
  def finish(rec, state, attrs) do
    update(rec, &Map.merge(&1, Map.merge(attrs, %{"state" => state, "finished_at" => now()})))
  end

  @doc "The land moved to `stage` (`check`, `lint`, `tests` or `merge`): its Jobs row shows it."
  def stage(rec, stage), do: update(rec, &Map.put(&1, "stage", stage))

  @doc "A callback for the lines of a land check's output: a stage marker line moves the land to that stage."
  def stage_sink(rec) do
    fn line ->
      case line_stage(line) do
        nil -> :ok
        stage -> stage(rec, stage)
      end
    end
  end

  @doc "The stage a line of the check's output starts (`== lint`, `== select tests`, `== tests`), else nil."
  def line_stage("== lint"), do: "lint"
  def line_stage("== select tests"), do: "tests"
  def line_stage("== tests"), do: "tests"
  def line_stage(_line), do: nil

  @doc "A result reached its session (its tool result, or its wake). `key` is `{topic, id}`."
  def delivered({topic, id}), do: update(%{"topic" => topic, "id" => id}, &Map.put(&1, "delivered", true))

  @doc "The land job the calling process queued, as `{topic, id}`, cleared; nil when it queued none."
  def take_current, do: Process.delete({__MODULE__, :current})

  defp update(%{"topic" => topic, "id" => id} = rec, fun) do
    case get(topic, id) do
      nil -> rec
      stored -> put(fun.(stored))
    end
  end

  defp put(%{"topic" => topic, "id" => id} = rec) do
    path = Path.join(dir(topic), id <> ".json")
    File.mkdir_p!(Path.dirname(path))
    :ok = Polianka.Persist.put(:land_job, path, rec)
    publish_row(rec)
    rec
  end

  # The land's row in its session's Jobs list: live while queued or running, `deleted` once it ends. Every write of
  # the record publishes it (put/1), so the row follows the land; the boot sweep ends the rows of lands that died.
  defp publish_row(%{"session" => sid, "topic" => topic} = rec) when is_binary(sid) and is_binary(topic) do
    live? = rec["state"] in ["queued", "running"]

    payload = %{
      "node" => sid,
      "id" => "land:" <> rec["id"],
      "kind" => "land",
      "name" => "land " <> to_string(rec["name"]),
      "status" => if(live?, do: "running", else: "done"),
      "started_at" => iso(rec["queued_at"]),
      "last_line" => rec["stage"] || rec["state"],
      "deleted" => not live?,
      "at" => iso(now())
    }

    Polianka.Broker.Glue.publish(sid, topic, "subagent.updated", payload)
  end

  defp publish_row(_rec), do: :ok

  defp iso(ms), do: ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()

  @doc "Boot sweep: ends the lands of every topic whose process died with the last VM (see `recover/1`)."
  def sweep_boot do
    case File.ls(Path.join(data_root(), "land-jobs")) do
      {:ok, topics} -> Enum.each(topics, &recover/1)
      _ -> :ok
    end
  end

  # ------------------------------------------------------------------ reads

  @doc false
  def get(topic, id) do
    if String.match?(id, ~r/\A[A-Za-z0-9_]+\z/), do: read(Path.join(dir(topic), id <> ".json")), else: nil
  end

  @doc false
  def list(topic) do
    case File.ls(dir(topic)) do
      {:ok, names} ->
        names
        |> Enum.filter(&String.ends_with?(&1, ".json"))
        |> Enum.flat_map(fn n -> List.wrap(read(Path.join(dir(topic), n))) end)

      _ ->
        []
    end
  end

  defp read(path), do: Polianka.Persist.get(:land_job, path)

  @doc """
  Ends the lands of `topic` whose process is gone: `landed` when the tip is in main and the tree is removed, else
  `interrupted`. Runs before each read of the topic, so a restart shows at once.
  """
  def recover(topic) do
    for rec <- list(topic), rec["state"] in ["queued", "running"], not alive?(rec), do: end_orphan(rec)
    :ok
  end

  defp interrupted_text(%{"kind" => "merge"} = rec),
    do:
      "interrupted by a restart before it finished: #{rec["main"]} may not have the merge; check it with hub_worktree{op:\"list\"} before you merge again"

  defp interrupted_text(rec),
    do:
      "interrupted by a restart before it finished; nothing was landed. Retry with hub_worktree{op:\"land\", name:\"#{rec["name"]}\", ...}"

  defp end_orphan(rec) do
    main_sha = rev(rec["repo"], "refs/heads/#{rec["main"]}")
    tip = rec["tip"]

    if is_binary(tip) && main_sha && Util.ancestor?(rec["repo"], tip, main_sha) do
      tree =
        if removed?(rec),
          do: "its tree is removed",
          else: "its tree is still there: remove it with hub_worktree{op:\"remove\"}"

      finish(rec, "landed", %{
        "main_sha" => main_sha,
        "text" => "landed (recovered after a restart): #{rec["main"]} is at #{Util.short(main_sha)}; #{tree}"
      })
    else
      finish(rec, "interrupted", %{"code" => "interrupted", "text" => interrupted_text(rec)})
    end
  end

  defp removed?(%{"path" => path}), do: is_binary(path) and not File.exists?(path)
  defp removed?(_), do: false

  defp alive?(%{"boot" => b, "pid" => p}) do
    b == boot() and
      case pid_of(p) do
        nil -> false
        pid -> Process.alive?(pid)
      end
  end

  defp alive?(_), do: false

  defp pid_string(pid), do: pid |> :erlang.pid_to_list() |> List.to_string()

  defp pid_of(s) do
    :erlang.list_to_pid(String.to_charlist(s))
  rescue
    ArgumentError -> nil
  end

  defp rev(repo, ref) when is_binary(repo) do
    case Git.run(repo, ["rev-parse", "--verify", "-q", ref], timeout: 30_000) do
      {:ok, o} -> String.trim(o)
      _ -> nil
    end
  end

  defp rev(_, _), do: nil

  @doc """
  The finished lands of `sid` in `topic` that did not reach it (a failed wake, or a call that ended first), oldest
  first. Each one's `delivered/1` is set once its text is shown.
  """
  def pending(topic, sid) do
    recover(topic)

    for rec <- list(topic), rec["session"] == sid, rec["state"] in @terminal, rec["delivered"] != true do
      rec
    end
    |> Enum.sort_by(& &1["queued_at"])
  end

  @doc "The text of undelivered results, one line each."
  def pending_text(recs) do
    Enum.map_join(recs, "", fn r ->
      "[land] #{r["name"]} #{r["state"]}: #{r["text"] || r["code"] || "no reason recorded"} (#{r["id"]})\n"
    end)
  end

  @doc """
  `hub_worktree{op:"land_status"}`: the latest land of `name`, or the land with id `handle`. Returns `{text, record}`.
  """
  def status(topic, name, handle) do
    recover(topic)

    rec =
      cond do
        handle != "" -> get(topic, handle)
        name != "" -> list(topic) |> Enum.filter(&(&1["name"] == name)) |> Enum.max_by(& &1["queued_at"], fn -> nil end)
        true -> Util.fail("invalid_args", "land_status needs name (a tree) or handle (a land id)")
      end

    case rec do
      nil ->
        what = if handle != "", do: "with id #{handle}", else: "for #{name}"

        Util.fail(
          "not_found",
          "no land #{what} in this topic. Lands are listed by their tree name; make one with hub_worktree{op:\"land\"}."
        )

      rec ->
        {status_text(rec), rec}
    end
  end

  defp status_text(rec) do
    attempt = if rec["state"] in ["queued", "running"], do: ", attempt #{rec["attempt"] + 1}", else: ""

    [
      "Land of #{rec["name"]} (#{rec["id"]}): #{rec["state"]}#{attempt}",
      "queued #{clock(rec["queued_at"])}",
      rec["started_at"] && "started #{clock(rec["started_at"])}",
      rec["finished_at"] && "finished #{clock(rec["finished_at"])}",
      rec["text"],
      rec["gate_log"] && File.exists?(rec["gate_log"]) && "gate output: #{rec["gate_log"]}"
    ]
    |> Enum.reject(&(&1 in [nil, false]))
    |> Enum.join(". ")
  end

  defp clock(ms), do: ms |> DateTime.from_unix!(:millisecond) |> Calendar.strftime("%H:%M:%SZ")

  # ------------------------------------------------------------------ housekeeping

  # records delivered more than 7 days ago, and gate logs older than 14 days
  defp prune(topic) do
    now = now()

    for rec <- list(topic),
        rec["delivered"] == true,
        rec["state"] in @terminal,
        (rec["finished_at"] || 0) < now - @keep_records_ms do
      File.rm(Path.join(dir(topic), rec["id"] <> ".json"))
    end

    gate = Path.join([data_root(), "land-gate", topic])

    case File.ls(gate) do
      {:ok, names} ->
        Enum.each(names, fn n ->
          p = Path.join(gate, n)
          if mtime_ms(p, now) < now - @keep_gate_ms, do: File.rm(p)
        end)

      _ ->
        :ok
    end

    :ok
  end

  defp mtime_ms(path, default) do
    case File.stat(path, time: :posix) do
      {:ok, %{mtime: s}} -> s * 1000
      _ -> default
    end
  end

  defp now, do: System.system_time(:millisecond)
end
