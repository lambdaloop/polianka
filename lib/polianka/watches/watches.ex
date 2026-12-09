defmodule Polianka.Watches do
  @moduledoc """
  Watches for one topic: a supervisor holding the `Hub` and a DynamicSupervisor of `Watch` processes, plus the
  public API used by the hub_watch / hub_watches tools. Host wiring (emit, wake, owner resolution) comes in as `cfg`
  callbacks so this module has no dependency on the topic process.

  Two paths, chosen by the hub cfg alone (no per-topic switch): a hub whose cfg has a `:records_store` (every hub in
  prod) goes through records (`Polianka.Watches.Records`, the reconciler arms and wakes); a hub without one (tests,
  no store running) arms and wakes on the hub directly (`Polianka.Watches.Hub.Wakes`).
  """
  use Supervisor
  alias Polianka.Watches.{Core, Hub, Records, Runner}

  @defaults %{
    emit: &__MODULE__.noop4/4,
    wake: &__MODULE__.no_wake/4,
    resolve_owner: &__MODULE__.same_owner/1,
    owner_name: &Function.identity/1,
    default_cwd: &__MODULE__.home/1,
    guard_config: &__MODULE__.nil1/1,
    infra_now: &__MODULE__.nil0/0,
    hard_stop: &__MODULE__.noop2/2,
    manager_line: &__MODULE__.noop2/2,
    now: &__MODULE__.now_ms/0,
    run: &Runner.run/4,
    run_sandboxed: &Runner.run/5,
    scope_of: &__MODULE__.open_scope/1,
    sandboxed: false,
    min_every: 15,
    batch_ms: 2000,
    tick_ms: 10_000,
    max_parallel: 4
  }

  def noop4(_, _, _, _), do: :ok
  def noop2(_, _), do: :ok
  def no_wake(_, _, _, _), do: :delivered
  def same_owner(o), do: {o, nil}
  def home(_), do: System.user_home!()
  def nil1(_), do: nil
  def nil0, do: nil
  @doc "Default scope: no sandbox, logs readable anywhere (library use without a host)."
  def open_scope(_), do: %{sandbox: nil, roots: :any}
  def now_ms, do: System.system_time(:millisecond)

  @doc "opts: `name:` (hub name, required), `cfg:` map overriding defaults."
  def start_link(opts), do: Supervisor.start_link(__MODULE__, opts)

  def child_spec(opts),
    do: %{id: {__MODULE__, opts[:name]}, start: {__MODULE__, :start_link, [opts]}, type: :supervisor}

  @impl true
  def init(opts) do
    name = Keyword.fetch!(opts, :name)
    cfg = @defaults |> Map.merge(Map.new(opts[:cfg] || %{})) |> Map.put_new(:topic, inspect(name))
    dsup = Module.concat(name, WatchSup)
    store = Module.concat(name, Store)

    Supervisor.init(
      [
        %{id: :store, start: {Agent, :start_link, [fn -> %{} end, [name: store]]}},
        {DynamicSupervisor, name: dsup, strategy: :one_for_one},
        {Hub, name: name, cfg: cfg, dsup: dsup, store: store}
      ],
      strategy: :rest_for_one
    )
  end

  @doc """
  Arm a watch. Returns `{:ok, text, details}` or `{:error, msg}` (TS register). Goes through records (spec c11,
  `Polianka.Watches.Records`): writes only the wanted record and the reconciler arms it; a hub without a records
  store arms on the hub directly.
  """
  def register(hub, spec, caller),
    do: Records.register(cfg(hub), spec, caller, fn -> register_now(hub, spec, caller) end)

  @doc "The hub's cfg map (records store lookups); `%{}` when the hub does not answer."
  def cfg(hub) do
    GenServer.call(hub, :cfg, 5_000)
  catch
    :exit, _ -> %{}
  end

  @doc "Arm a watch on the hub directly (the reconciler's path, and a hub without a records store)."
  def register_now(hub, spec, caller) do
    case GenServer.call(hub, {:register, spec, caller}, 5_000) do
      {:error, _} = e ->
        e

      {:ok, pid, w, advisory} ->
        {w, r} =
          try do
            {:ok, w, r} = GenServer.call(pid, :check_now, 660_000)
            {w, r}
          catch
            :exit, _ -> {w, nil}
          end

        r = r || %{exit: nil, ms: 0, stdout: "", stderr: ""}
        excerpt = Core.truncate(w["checks"]["last_excerpt"] || "", 160)
        matched = w["state"] != "armed"
        warnings = if(advisory, do: [advisory], else: []) ++ first_check_warnings(w, r)

        lines =
          [
            ~s(Watch #{w["id"]} "#{w["name"]}" armed: every #{Core.fmt_dur(w["spec"]["every"])}, first check exit #{r.exit || "null"} → "#{excerpt}".)
          ] ++
            if(matched, do: ["The first check already matched: watch is #{w["state"]} (#{w["end_reason"]})."], else: []) ++
            warnings

        {:ok, Enum.join(lines, "\n"),
         %{
           "id" => w["id"],
           "name" => w["name"],
           "next_check_at" => Core.iso(w["checks"]["next_at"]),
           "first_check" => %{"exit_code" => r.exit, "ms" => r.ms, "excerpt" => excerpt, "matched" => matched},
           "warnings" => warnings
         }}
    end
  end

  # the first check is a dry run: say plainly when the command itself is broken or a rule fired on it
  defp first_check_warnings(w, r) do
    out = "#{r.stdout}\n#{r.stderr}"

    hint = Core.error_hint(r.stderr)

    broken =
      cond do
        hint ->
          [hint]

        r.exit in [126, 127] or out =~ ~r/command not found|No such file or directory|Permission denied/ ->
          [
            "The check command looks broken (exit #{r.exit || "null"}: #{Core.truncate(String.trim(r.stderr || ""), 160)}); a path or command your session sees may be missing from the sandbox the check runs in. Fix it with hub_watch edit or remove and re-register."
          ]

        true ->
          []
      end

    fired =
      if w["state"] == "failed",
        do: [
          "fail_when matched on the very first check (#{w["end_reason"]}). If the job has not really failed, the fail_when rule is wrong: re-register with a narrower one."
        ],
        else: []

    broken ++ fired ++ stale_warnings(w)
  end

  # old text: the regex matched lines already in the output. The watch stays armed and fails only on later matches.
  defp stale_warnings(w) do
    case map_size(w["checks"]["fail_base"] || %{}) do
      0 ->
        []

      _ ->
        n = w["checks"]["fail_base"] |> Map.values() |> Enum.sum()

        [
          "fail_when matched #{n} line(s) already in the output at registration. That old text does not fail the watch: only matching lines that appear later do. If the job has really failed already, the watch will not fire on it: cancel it and re-register with a narrower fail_when."
        ]
    end
  end

  @doc "Re-arm watches, guards and undelivered wakes (`watch_wakes` outbox rows) from the projection after a restart."
  def restore(hub, rows, guard_rows \\ [], wake_rows \\ []),
    do: GenServer.call(hub, {:restore, rows, guard_rows, wake_rows}, 5_000)

  @doc "Counts (and ids) of the last restore's carryover: started / converted / closed / failed."
  def carryover(hub), do: GenServer.call(hub, :carryover, 5_000)

  def get(hub, id_or_name),
    do:
      with(
        pid when is_pid(pid) <- GenServer.call(hub, {:lookup, id_or_name}, 5_000),
        do: GenServer.call(pid, :get, 5_000)
      )

  def list(hub),
    do:
      hub
      |> GenServer.call(:armed, 5_000)
      |> Enum.flat_map(fn {_, pid} ->
        try do
          [GenServer.call(pid, :get, 5_000)]
        catch
          :exit, _ -> []
        end
      end)

  def list_text(hub) do
    case list(hub) do
      [] ->
        "No armed watches."

      ws ->
        Enum.map_join(ws, "\n", fn w ->
          "#{w["name"]} (#{w["id"]}) every #{Core.fmt_dur(w["spec"]["every"])} · checks #{w["checks"]["count"]}#{if w["progress"]["pct"], do: " · #{w["progress"]["pct"]}%", else: ""}"
        end)
    end
  end

  def unregister(hub, id_or_name, reason, by \\ "agent"),
    do:
      Records.unregister(cfg(hub), record_id(hub, id_or_name), reason, by, fn ->
        unregister_now(hub, id_or_name, reason, by)
      end)

  def edit(hub, id_or_name, changes, by \\ "agent"),
    do:
      Records.edit(cfg(hub), record_id(hub, id_or_name), changes, by, fn ->
        edit_now(hub, id_or_name, changes, by)
      end)

  # the watch id for a name or id: the armed watch's id, else the argument itself (a record not armed yet)
  defp record_id(hub, id_or_name) do
    case get(hub, id_or_name) do
      %{"id" => id} -> id
      _ -> id_or_name
    end
  catch
    :exit, _ -> id_or_name
  end

  def unregister_now(hub, id_or_name, reason, by \\ "agent") do
    case GenServer.call(hub, {:lookup, id_or_name}, 5_000) do
      nil -> {:error, "no armed watch #{id_or_name}"}
      pid -> GenServer.call(pid, {:unregister, reason, by}, 5_000)
    end
  end

  def edit_now(hub, id_or_name, changes, by \\ "agent") do
    case GenServer.call(hub, {:lookup, id_or_name}, 5_000) do
      nil -> {:error, "no armed watch #{id_or_name}"}
      pid -> GenServer.call(pid, {:edit, changes, by}, 5_000)
    end
  end

  def check_now(hub, id_or_name) do
    case GenServer.call(hub, {:lookup, id_or_name}, 5_000) do
      nil -> {:error, "no armed watch #{id_or_name}"}
      pid -> with {:ok, w, _r} <- GenServer.call(pid, :check_now, 660_000), do: {:ok, w}
    end
  end

  def guards(hub), do: GenServer.call(hub, :guards, 5_000)
  def reset_guard(hub, group, by \\ %{"kind" => "human"}), do: GenServer.call(hub, {:reset_guard, group, by}, 5_000)
  def submit_verdict(hub, cmd, node), do: GenServer.call(hub, {:submit_verdict, cmd, node}, 5_000)
  def on_diagnosis(hub, node, type, manager?), do: GenServer.call(hub, {:on_diagnosis, node, type, manager?}, 5_000)
  @doc "The owner session is live again: deliver the wakes held while it was away."
  def owner_resumed(hub, owner), do: GenServer.cast(hub, {:owner_resumed, owner})

  @doc "Archive (on = true) or unarchive a topic's watches: pause every armed watch and hold its wakes, or resume both."
  def topic_pause(hub, on?, why), do: GenServer.cast(hub, {:topic_pause, on?, why})

  @doc "The owner session completed or was killed: its watches are removed, except those with on_owner_end: keep."
  def owner_ended(hub, owner, why), do: GenServer.cast(hub, {:owner_ended, owner, why})

  @doc """
  The web `watch_ctl` op (TS actions.ts watch_ctl): `%{"guard" => g, "op" => "reset_guard"}` clears a tripped
  (advisory or hard-stopped) guard as Lili; `%{"watch" => id, "op" => "check_now"}` runs a check now.
  """
  def ctl(hub, %{"op" => "reset_guard"} = a, by) do
    g = to_string(a["guard"] || a["group"] || "default")
    reset_guard(hub, g, Map.merge(%{"kind" => "human", "via" => "web"}, Core.stringify(by || %{})))
    {:ok, (guards(hub)[g] || %{})["state"] || "ok"}
  end

  def ctl(hub, %{"op" => "check_now", "watch" => w}, _by) when is_binary(w), do: check_now(hub, w)
  def ctl(_, a, _), do: {:error, "watch_ctl: unknown op #{inspect(a["op"])}"}

  def hub_up(hub, up), do: GenServer.call(hub, {:hub_up, up}, 5_000)
end
