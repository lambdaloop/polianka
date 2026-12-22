defmodule Polianka.Edge.Runtime.Models do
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
  alias Polianka.Harness.H
  import Polianka.Edge.Runtime.Mirror, only: [row: 2]
  require Logger
  alias Polianka.Jcode.Effort
  import Polianka.Edge.Runtime.SyncRpc, except: [rpc_requests: 1, sync_rpc_result: 3]
  import Polianka.Edge.Runtime.Util
  alias Polianka.Edge.Runtime
  alias Polianka.Edge.Runtime.Answers
  alias Polianka.Edge.Runtime.Launch
  alias Polianka.Edge.Runtime.Rpc
  alias Polianka.Records.Settings, as: RecSettings
  # config.toml of a home, read at most once per @config_ttl_ms per file: a spawn runs up to four of these reads
  # inline in the edge runtime, and on the shared NFS home each one can take 100-200 ms under host load.
  @config_ttl_ms 5_000
  # how long a read-back or a settle waits for jcode's runtime info
  @learn_wait_ms 15_000

  # the wire effort of a session's stored level for its model, or nil when the row holds no valid level (jcode keeps its own)
  @doc false
  def launch_effort(s, model \\ nil) do
    level = s["thinking"]

    case Effort.check(level, model || s["model"]) do
      :ok -> Effort.wire(level)
      _ -> nil
    end
  end

  @doc false
  def spawn_effort_arg(%{"spawn" => %{"effort" => e}}), do: e
  def spawn_effort_arg(_), do: nil

  # a spawn's effort: the picked level when valid for its model; without a pick the model's config default (never low,
  # so jcode's own seeded default never runs). Unknown model: the row stays unset until jcode reports one.
  @doc false
  def spawn_effort(s, nil) do
    case s["model"] do
      m when is_binary(m) and m != "" -> {:ok, Map.put(s, "thinking", Effort.planned(m))}
      _ -> {:ok, s}
    end
  end

  def spawn_effort(s, pick) do
    case Effort.check(pick, s["model"]) do
      :ok -> {:ok, Map.put(s, "thinking", pick)}
      {:error, :off_always_on} -> {:error, "thinking not applied: off is not available on #{s["model"]}"}
      {:error, _} -> {:error, "spawn: #{inspect(pick)} is not a thinking level (#{Enum.join(Effort.levels(), ", ")})"}
    end
  end

  @doc false
  def pin_effort(home, level), do: H.pin_effort(home, level)

  # every launch: the home's config.toml takes Lili's current provider profiles (HomeFiles.follow_providers), so a
  # custom provider she adds to ~/.jcode/config.toml is in the session's model list; then a manager's effort is pinned
  @doc false
  def prepare_home(home, s) do
    H.follow_providers(home, user_jcode_home())
    pin_manager_effort(home, s)
  end

  # a manager's home config is never rewritten from its row: jcode starts its provider at the config's effort
  # (often low) until the stored one is applied on restore, so the row's effort is pinned into it at launch
  @doc false
  def pin_manager_effort(home, s) do
    if s["role"] in ["manager", "root"], do: pin_effort(home, launch_effort(s))
  end

  @doc false
  # the model a spawn without one will run: the `[provider] default_model` of Lili's jcode config, else of the home,
  # else Haiku 5.5. A parent's model is not inherited: a manager on Opus must not make every child Opus.
  def planned_model(st, s) do
    mgr = Launch.legacy_home_layout(st, s["topic"])
    home = s["home"] || (mgr && mgr["home"]) || Launch.edge_home(st)
    config_default_model(user_jcode_home()) || config_default_model(home) || Polianka.Config.get(:default_session_model)
  rescue
    _ -> nil
  end

  # cached in :persistent_term under {Runtime, path} as {checked_at, mtime, result}: inside the ttl the cached text is
  # served, after it one stat decides whether the file changed (the text is read again only then)
  @doc false
  def read_config(path) do
    now = System.monotonic_time(:millisecond)
    ttl = Polianka.Config.get(:config_ttl_ms) || @config_ttl_ms
    key = {Runtime, path}

    case :persistent_term.get(key, nil) do
      {at, _mt, res} when now - at < ttl ->
        res

      {_at, mt, res} when mt != nil ->
        case File.stat(path, time: :posix) do
          {:ok, %{mtime: ^mt}} -> cache_config(key, now, mt, res)
          other -> read_config_fresh(key, path, now, other)
        end

      _ ->
        read_config_fresh(key, path, now, File.stat(path, time: :posix))
    end
  end

  @doc false
  def read_config_fresh(key, path, now, stat) do
    mt = with {:ok, %{mtime: m}} <- stat, do: m
    cache_config(key, now, if(is_integer(mt), do: mt), File.read(path))
  end

  @doc false
  def cache_config(key, now, mt, res) do
    :persistent_term.put(key, {now, mt, res})
    res
  end

  @doc false
  def user_jcode_home,
    do: Polianka.Config.get(:user_jcode_home) || Path.join(System.user_home() || "/nonexistent", ".jcode")

  @doc false
  def put_new_blank(s, k, v), do: if(blank_nil(s[k]) || is_nil(v), do: s, else: Map.put(s, k, v))

  @doc false
  def config_default_model(home) when is_binary(home) do
    with {:ok, bin} <- read_config(Path.join(home, "config.toml")) do
      sec = bin |> String.split(~r/^\s*\[/m) |> Enum.find("", &String.starts_with?(&1, "provider]"))
      m = Regex.run(~r/^\s*default_model\s*=\s*"([^"]+)"/m, sec, capture: :all_but_first)
      pr = Regex.run(~r/^\s*default_provider\s*=\s*"([^"]+)"/m, sec, capture: :all_but_first)

      case {m, pr} do
        {[m], [p]} -> if String.contains?(m, "/"), do: m, else: "#{p}/#{m}"
        {[m], _} -> m
        _ -> nil
      end
    else
      _ -> nil
    end
  end

  def config_default_model(_), do: nil

  # the session starts on its spawn's model and thinking level (an adopted one: what the TS host ran).
  # A session is :connecting for several seconds after start (create_session), and Session.Server refuses
  # raw requests until then, so each request waits for the connection (a refusal used to be dropped
  # silently and the session ran on jcode's config default, opus low). The model goes out as the
  # provider-qualified spec the picker path sends (`claude:<id>`).
  # A pick made while the session starts is recorded on the row and sent by its own path, which also waits for the
  # connection: the restore reads the row when it begins and, before each attempt, gives way when the row's model or
  # thinking changed since (a stale spawn value sent after the pick used to override it).
  @doc """
  `restore_model/5` for a launch: a model jcode refuses stops the session (no prompt runs on another model),
  tells its manager why, and raises with the reason, which the launch reports as its error.
  """
  def restore_or_stop(st, m, sid, s, origin) do
    with {:error, why} <- restore_model(st, m, sid, s, origin) do
      text = "model #{s["model"]} refused, so the session did not start: #{why}"

      try do
        Polianka.Edge.Runtime.Ops.stop_bounded(st.o, sid)
      rescue
        e -> Logger.warning("edge runtime: stop of #{sid} after a refused model: #{Exception.message(e)}")
      end

      Polianka.Edge.Runtime.HostDeps.manager_line(sid, "[polianka] #{s["name"] || sid} failed to start: #{text}")
      raise text
    end
  end

  @doc false
  def restore_model(st, m, sid, s0, origin) do
    deadline = System.monotonic_time(:millisecond) + Polianka.Config.get(:restore_model_wait_ms)
    s = Map.merge(s0, reject_nil(row(st, sid) || %{}))
    model_reqs = restore_model_reqs(st, m, sid, s, deadline)

    case model_reqs do
      {:error, why} ->
        {:error, why}

      model_reqs ->
        # a spawn and a relaunch send the stored effort when it is valid; a blank one is left to jcode
        Enum.reduce(model_reqs ++ effort_reqs(launch_effort(s)), :ok, fn body, acc ->
          res = Rpc.request_when_connected(m, sid, body, deadline, fn -> not picked_since?(st, sid, s, body) end)
          if H.kind(body) == :set_effort, do: log_effort(st, s, H.setting(body), origin, effort_outcome(res))
          note_unapplied(st, s, body, res)
          if acc == :ok, do: refused(body, res), else: acc
        end)
    end
  end

  # jcode refused the model the session was started with: the launch stops (it never runs jcode's default)
  # (jcode's own answer is text; a timeout or a transport error is not a refusal)
  defp refused(body, {:error, e}) when is_binary(e) do
    if H.kind(body) == :set_model, do: {:error, "#{H.setting(body)} refused: #{e}"}, else: :ok
  end

  defp refused(_body, _res), do: :ok

  # the row's setting this restore request carries differs from the one it was built from: a pick came in meanwhile
  defp picked_since?(st, sid, s, body) do
    key = if H.kind(body) == :set_model, do: "model", else: "thinking"

    case row(st, sid) do
      %{} = now -> Map.has_key?(now, key) and now[key] != s[key]
      _ -> false
    end
  end

  defp effort_reqs(nil), do: []
  defp effort_reqs(wire), do: [H.set_effort(wire)]

  # a session connected (Session.Server -> HostDeps.connected): the row is read now, in the edge, before any request of
  # the new connection is adopted into it (casts arrive in order); the check runs in a task. A starting session is left
  # to its launch restore. The session holds its prompts until `hold` ({pid, ref}) is released here, after model and
  # effort are both sent, so no prompt runs on jcode's restored model or on the new model with the old effort.
  # Returns `st` unchanged.
  @doc false
  def on_connected(st, m, sid, hold \\ nil) do
    # records lane B: the settings runner applies and releases the hold (Polianka.Records.Settings); the check here
    # runs only while the runner is down
    if RecSettings.on_connected(st, m, sid, hold) == :handled,
      do: st,
      else: old_on_connected(st, m, sid, hold)
  end

  defp old_on_connected(st, m, sid, hold) do
    case row(st, sid) do
      %{"status" => s} = r when s != "starting" ->
        want = Map.take(r, ["model", "thinking", "picked_at"])

        Task.Supervisor.start_child(Polianka.Tasks, fn ->
          try do
            reassert(st, m, sid, want)
          after
            release_hold(hold)
          end
        end)

      _ ->
        release_hold(hold)
    end

    st
  end

  defp release_hold({pid, ref}) when is_pid(pid), do: send(pid, {:model_hold_done, ref})
  defp release_hold(_), do: :ok

  # Every connect that is not a launch (a reattach to a reused daemon, a daemon relaunched under a live session, a
  # manager reopened after its topic was closed) checks what jcode runs against the row: jcode restores its own saved
  # session (or its config default), and that need not be the pick (2026-12-04: the manager's pick, sonnet high, came
  # back as haiku xhigh after a topic close, and the next request adopted haiku into the row). `want` is the row as it
  # was when the connect was reported, before any request of the new connection could be adopted into it. What
  # differs is sent again; a pick made meanwhile (a new picked_at on the row) wins.
  @doc false
  def reassert(st, m, sid, want, origin \\ "reconnect") do
    deadline = System.monotonic_time(:millisecond) + Polianka.Config.get(:restore_model_wait_ms)
    have = readback_attrs(runtime_info(m, %{"id" => sid}, deadline) || %{})
    s = Map.merge(row(st, sid) || %{"id" => sid}, want)
    {model_reqs, _} = model_plan(st, m, sid, s, want, have, deadline)
    wire = launch_effort(s)

    effort_reqs =
      if wire != nil and (model_reqs != [] or from_wire(wire) != have["thinking"]), do: [H.set_effort(wire)], else: []

    reqs = model_reqs ++ effort_reqs

    if reqs != [],
      do:
        Logger.info(
          "session #{sid}: jcode runs #{have["model"]} #{have["thinking"]} after a connect, the row says #{want["model"]} #{want["thinking"]}: sending the row's"
        )

    for body <- reqs do
      res = Rpc.request_when_connected(m, sid, body, deadline, fn -> row_pick(st, sid) == want["picked_at"] end)
      if H.kind(body) == :set_effort, do: log_effort(st, s, H.setting(body), origin, effort_outcome(res))
      note_unapplied(st, s, body, res)
    end

    :ok
  end

  # the same model whatever the spelling (claude/x, anthropic/x, claude:x, x); an unknown wanted model is never sent
  # records lane B: send the wanted model and effort where jcode runs something else, then read back what it runs.
  # Returns {what jcode runs, the sends that failed}; nothing is written to the row here.
  @doc false
  def apply_want(st, m, sid, want) do
    deadline = System.monotonic_time(:millisecond) + Polianka.Config.get(:restore_model_wait_ms)
    have = readback_attrs(runtime_info(m, %{"id" => sid}, deadline) || %{})
    s = Map.merge(row(st, sid) || %{"id" => sid}, want)
    {model_reqs, model_fails} = model_plan(st, m, sid, s, want, have, deadline)
    wire = launch_effort(s)

    effort_reqs =
      if wire != nil and (model_reqs != [] or from_wire(wire) != have["thinking"]), do: [H.set_effort(wire)], else: []

    fails =
      model_fails ++
        for body <- model_reqs ++ effort_reqs,
            res = Rpc.request_when_connected(m, sid, body, deadline, fn -> true end),
            res not in [:ok, :superseded] and not match?({:ok, _}, res),
            do: "#{H.setting(body)}: #{inspect(res, limit: 5)}"

    {if(model_reqs ++ effort_reqs == [], do: have, else: read_back(m, sid)), fails}
  end

  @doc false
  def same_model(want, have), do: same_model?(want, have)

  defp same_model?(want, have) do
    case known_model(want) do
      nil -> true
      w -> model_id(w) == model_id(have)
    end
  end

  defp model_id(m) when is_binary(m), do: m |> String.split(["/", ":"]) |> List.last()
  defp model_id(_), do: nil

  defp row_pick(st, sid), do: (row(st, sid) || %{})["picked_at"]

  # the row fields of a pick plus its mark: a reconnect check that started before it gives way to it
  @doc false
  def picked(choice), do: Map.put(choice, "picked_at", System.system_time(:microsecond))

  # {requests to send, failure texts}: a wanted model jcode does not list is a failure, never a crash
  defp model_plan(st, m, sid, s, want, have, deadline) do
    if same_model?(want["model"], have["model"]) do
      {[], []}
    else
      case restore_model_reqs(st, m, sid, s, deadline) do
        {:error, why} -> {[], ["model: #{inspect(why, limit: 5)}"]}
        reqs -> {reqs, []}
      end
    end
  end

  defp restore_model_reqs(st, m, sid, s, deadline) do
    {provider, id} = model_of(%{"model" => s["model"]})
    # a stored or configured model is checked against the live catalog (a short name is resolved there)
    checked =
      if id in [nil, ""] or not function_exported?(m, :call, 3),
        do: {:ok, {provider, id}},
        else: resolve_short({provider, id}, fn body -> Rpc.call_when_connected(m, sid, body, deadline, true) end)

    case checked do
      # a model jcode does not list: the session says so and its launch stops (never jcode's default)
      {:error, why} ->
        model_note(st, s, why)
        {:error, why}

      {:ok, {p, i}} ->
        if(i in [nil, ""], do: [], else: [H.set_model(H.model_spec(p, i))])
    end
  end

  defp note_unapplied(_st, _s, _body, :ok), do: :ok
  defp note_unapplied(_st, _s, _body, {:ok, _}), do: :ok
  defp note_unapplied(_st, _s, _body, :superseded), do: :ok

  defp note_unapplied(st, s, body, other) do
    note = "#{H.setting(body)} not applied: #{inspect(other, limit: 5)}"
    if H.kind(body) == :set_model, do: model_note(st, s, note), else: effort_note(st, s, note)
  end

  # the session row says why its model or effort is not the one asked for (and the log keeps it)
  @doc false
  def model_note(st, s, why), do: setting_note(st, s, "model", why)
  @doc false
  def effort_note(st, s, why), do: setting_note(st, s, "effort", why)

  # jcode reasoning effort -> polianka level (the reverse of Effort.wire: none is off)
  defp from_wire(effort), do: Effort.from_wire(effort)

  # jcode's answer to get_runtime_info (bounded wait), nil when it has none; read back for a refused switch
  defp runtime_info(m, s, deadline) do
    deadline = min(deadline, System.monotonic_time(:millisecond) + @learn_wait_ms)

    with true <- function_exported?(m, :call, 3),
         {:ok, %{} = info} <- Rpc.call_when_connected(m, s["id"], %{req: "get_runtime_info"}, deadline, true) do
      info
    else
      _ -> nil
    end
  end

  # a model name jcode or the boot row reports (nil while unknown)
  @doc false
  def known_model(model) when model in [nil, "", "unknown"], do: nil
  def known_model(model), do: model

  # the model a live jcode session reports (nil until it has reported one)
  @doc false
  def live_model(m, id) do
    case Answers.safe_info(m, id) do
      %{model: model} when is_binary(model) and model not in ["", "unknown"] -> model
      _ -> nil
    end
  end

  # every effort sent to jcode lands in the hub event log (session.effort): what, why (origin) and the outcome
  @doc false
  def log_effort(st, s, effort, origin, outcome) do
    Runtime.publish(
      st,
      s,
      "session.effort",
      reject_nil(%{"effort" => effort, "origin" => origin, "model" => s["model"], "outcome" => outcome})
    )
  end

  @doc false
  def effort_outcome(:superseded), do: "superseded by a pick"
  def effort_outcome({:error, e}), do: "error: #{inspect(e, limit: 5)}"
  def effort_outcome(_), do: "ok"

  @doc false
  def setting_note(st, s, what, why) do
    Logger.warning("edge runtime: #{s["id"]} #{what} not set: #{why}")
    Runtime.publish(st, s, "session.status", %{"status_detail" => "#{what} not set: #{why}"})
  end

  # What jcode answers to a live switch: applied, queued (no answer in time: jcode applies it before its next request)
  # or refused. The hub never guesses: a refused pick is read back from jcode (get_runtime_info), so the row shows
  # what jcode runs and a refused pick does not stay on the row.
  @doc false
  def switch_outcome({:error, :timeout}), do: :queued
  def switch_outcome({:error, e}), do: {:refused, inspect(e, limit: 5)}
  def switch_outcome(_), do: :applied

  # the row values jcode reports: its model (as a spec) and its effort (as a level); what jcode does not report is left out
  @doc false
  def readback_attrs(%{} = info) do
    model =
      case info["model"] do
        model when is_binary(model) ->
          if known_model(model),
            do: if(is_binary(info["provider"]), do: H.model_spec(H.provider_key(info["provider"]), model), else: model)

        _ ->
          nil
      end

    thinking = if is_binary(info["reasoning_effort"]), do: from_wire(info["reasoning_effort"])
    reject_nil(%{"model" => model, "thinking" => thinking})
  end

  @doc false
  def settle_switch(st, s, kind, res) do
    what = if kind == :set_model, do: "model", else: "thinking"

    case switch_outcome(res) do
      :applied ->
        :ok

      :queued ->
        Runtime.publish(st, s, "session.status", %{"status_detail" => "#{what} queued: applies at jcode's next request"})

      {:refused, why} ->
        setting_note(st, s, what, why)
        keep = if kind == :set_model, do: ["model", "thinking"], else: ["thinking"]
        info = runtime_info(Runtime.mod(st), s, System.monotonic_time(:millisecond) + @learn_wait_ms) || %{}
        attrs = Map.take(readback_attrs(info), keep)

        if attrs != %{} do
          Runtime.update(st, s["id"], attrs)
          Runtime.publish(st, s, "session.status", attrs)
        end

        :ok
    end
  end

  # what jcode runs once a switch sent while it was connecting is answered: the row shows that
  @doc false
  def read_back(m, sid),
    do: readback_attrs(runtime_info(m, %{"id" => sid}, System.monotonic_time(:millisecond) + @learn_wait_ms) || %{})

  # a queued pick is recorded on the row at once, as a pick to a running session is: a launch restore that starts or
  # retries meanwhile reads the row and gives way to it, and a relaunch runs it (settle_done writes what jcode runs)
  @doc false
  def settle_queued(st, s, kind, r \\ nil) do
    st =
      with %{} <- r, {:ok, r} <- choice_for(s, r), choice when choice != %{} <- pick_attrs(r) do
        st = Runtime.update(st, s["id"], picked(choice))
        Runtime.publish(st, s, "session.status", choice)
        st
      else
        _ -> st
      end

    Runtime.publish(st, s, "session.status", %{
      "status_detail" => "#{what_of(kind)} queued: applies once the session connects"
    })
  end

  # the row fields a pick sets: its model (a model switch) and its level
  @doc false
  def pick_attrs(r),
    do: reject_nil(%{"model" => (r["type"] == "set_model" && model_choice(r)) || nil, "thinking" => level_of(r)})

  # the values a settled switch writes. An accepted one takes its model from the read-back; its thinking comes from
  # jcode's change report (pe_model), because an effort that was queued is applied later and a read-back taken now
  # would be older than that change. A refused one takes what jcode still runs.
  @doc false
  def settle_keep(kind, res) do
    cond do
      res["accepted"] != true and kind == "set_model" -> ["model", "thinking"]
      res["accepted"] != true -> ["thinking"]
      kind == "set_model" -> ["model"]
      true -> []
    end
  end

  # the reply of a switch sent while jcode was connecting: refused (or not connected in time) is said on the row;
  # what jcode reports is written to the row either way
  @doc false
  def settle_done(st, s, kind, res, attrs) do
    what = what_of(kind)
    keep = settle_keep(kind, res)

    unless res["accepted"] == true and res["connecting"] != true,
      do: setting_note(st, s, what, res["error"] || "jcode did not connect in time")

    case Map.take(attrs || %{}, keep) do
      %{} = a when map_size(a) > 0 ->
        Runtime.update(st, s["id"], a)
        Runtime.publish(st, s, "session.status", a)

      _ ->
        :ok
    end
  end

  defp what_of("set_model"), do: "model"
  defp what_of(_), do: "thinking"

  # A model / thinking choice is a wanted settings record (Polianka.Records.Settings.pick/5): a session that is not
  # running (stopped, idle after a restart, not started yet) answers "applies next_start" instead of refusing. With
  # no row or nothing to pick, `live` runs the request as is.
  @doc false
  def record_choice(st, c, r, live) do
    sid = sid(c)

    case choice_for(row(st, sid) || %{}, r) do
      {:error, e} ->
        {err(e), st}

      {:ok, r} ->
        choice = pick_attrs(r)

        # records lane B: the pick is a wanted record; the settings runner stores and sends it
        case RecSettings.pick(st, c, sid, row(st, sid), choice) do
          {:handled, reply} -> {reply, st}
          :pass -> live.(st, r)
        end
    end
  end

  # what a switch stores and sends: a pick is checked for its model; a model switch without a pick sends the
  # session's stored level resolved for the new model (never low by default, never off where thinking is always on)
  @doc false
  def choice_for(s, r) do
    model = if(r["type"] == "set_model", do: model_choice(r) || s["model"], else: s["model"])
    pick = level_of(r)

    cond do
      pick != nil and pick not in Effort.levels() ->
        {:error, "thinking not applied: #{pick} is not a thinking level (#{Enum.join(Effort.levels(), ", ")})"}

      pick == "off" and Effort.always_on?(model) ->
        {:error, "thinking not applied: off is not available on #{model}"}

      pick != nil ->
        {:ok, Map.put(r, "origin", "pick")}

      r["type"] == "set_model" ->
        level = if Effort.check(s["thinking"], model) == :ok, do: s["thinking"]
        {:ok, Map.merge(r, %{"level" => level, "origin" => "model_switch"})}

      true ->
        {:ok, r}
    end
  end

  @doc false
  def model_choice(%{"modelId" => id} = r) when is_binary(id) and id != "",
    do: if(is_binary(r["provider"]) and r["provider"] != "", do: "#{r["provider"]}/#{id}", else: id)

  def model_choice(%{"model" => m}) when is_binary(m) and m != "", do: m
  def model_choice(_), do: nil
end
