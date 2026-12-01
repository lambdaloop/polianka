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
  alias Polianka.Persist.Raw
  import Polianka.Edge.Runtime.Mirror, only: [row: 2, rows: 1]
  require Logger
  alias Polianka.Jcode.Effort
  import Polianka.Edge.Runtime.SyncRpc, except: [rpc_requests: 1, sync_rpc_result: 3]
  import Polianka.Edge.Runtime.Util
  alias Polianka.Edge.Runtime
  alias Polianka.Edge.Runtime.Answers
  alias Polianka.Edge.Runtime.Launch
  alias Polianka.Edge.Runtime.Rpc
  @live ~w(starting live)
  # how long a replay waits for jcode to name its model (get_runtime_info) when the stored model is unknown
  @learn_wait_ms 15_000
  @reported_levels ~w(off low medium high xhigh max)
  # config.toml of a home, read at most once per @config_ttl_ms per file: a spawn runs up to four of these reads
  # inline in the edge runtime, and on the shared NFS home each one can take 100-200 ms under host load.
  @config_ttl_ms 5_000

  # the wire effort of a session: its stored level for its model (Effort.resolve), as jcode names it. Never nil.
  @doc false
  def launch_effort(s, model \\ nil),
    do: s["thinking"] |> then(&Effort.resolve(&1, model || s["model"])) |> elem(0) |> Effort.wire()

  # once per runtime root (marker file): a stored low or none came from jcode's own Opus 5.5 default leaking into the
  # session row, not from a pick, so it is replaced by the planned effort. Picks after the marker are kept.
  @doc false
  def migrate_legacy_effort(st) do
    marker = Path.join(st.root, "effort_migration_v1")

    if File.exists?(marker) do
      st
    else
      legacy = for({_, s} <- rows(st), s["thinking"] in ["low", "none"], do: s)

      st =
        Enum.reduce(legacy, st, fn s, st ->
          level = Effort.planned(s["model"] || "")

          Logger.warning(
            "edge runtime: #{s["id"]} stored thinking #{s["thinking"]} replaced by #{level} (legacy leak, once)"
          )

          Runtime.publish(st, s, "session.status", %{"thinking" => level})
          Runtime.update(st, s["id"], %{"thinking" => level})
        end)

      File.mkdir_p!(st.root)
      Raw.write!(:marker, marker, "effort_migration_v1\n")
      st
    end
  end

  # once per runtime root (marker effort_migration_v2): a stored off from before the fix may belong to an always-on
  # model (jcode runs it as low), so the off sessions of the first boot after the fix get their planned effort at replay.
  # Offs picked after the marker are kept.
  @doc false
  def off_once_ids(st) do
    marker = Path.join(st.root, "effort_migration_v2")

    if File.exists?(marker) do
      MapSet.new()
    else
      File.mkdir_p!(st.root)
      Raw.write!(:marker, marker, "effort_migration_v2\n")
      for({id, %{"thinking" => "off"}} <- rows(st), into: MapSet.new(), do: id)
    end
  end

  # the stored effort is always a real level for its model: a missing, swarm, none or off-on-always-on value is
  # replaced by the planned one (logged, stored and published), never sent as low or left unset
  @doc false
  def settle_effort(st, s) do
    case Effort.resolve(s["thinking"], s["model"]) do
      {_, nil} ->
        {st, s}

      {level, reason} ->
        Logger.warning(
          "edge runtime: #{s["id"]} thinking #{inspect(s["thinking"])} on #{s["model"]} replaced by #{level} (#{reason})"
        )

        st = if row(st, s["id"]), do: Runtime.update(st, s["id"], %{"thinking" => level}), else: st
        Runtime.publish(st, s, "session.status", %{"thinking" => level})
        {st, Map.put(s, "thinking", level)}
    end
  end

  @doc false
  def spawn_effort_arg(%{"spawn" => %{"effort" => e}}), do: e
  def spawn_effort_arg(_), do: nil

  # a spawn's effort: the picked level when valid for its model, else the planned level (never low by default)
  @doc false
  def spawn_effort(s, nil), do: {:ok, Map.put(s, "thinking", Effort.planned(s["model"]))}

  def spawn_effort(s, pick) do
    case Effort.resolve(pick, s["model"]) do
      {level, nil} -> {:ok, Map.put(s, "thinking", level)}
      {_, :off_always_on} -> {:error, "thinking not applied: off is not available on #{s["model"]}"}
      {_, _} -> {:error, "spawn: #{inspect(pick)} is not a thinking level (#{Enum.join(Effort.levels(), ", ")})"}
    end
  end

  @doc false
  def pin_effort(home, level), do: H.pin_effort(home, level)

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
  @doc false
  def restore_model(st, m, sid, s, origin) do
    deadline = System.monotonic_time(:millisecond) + Polianka.Config.get(:restore_model_wait_ms)
    model_reqs = restore_model_reqs(st, m, sid, s, deadline)

    # the stored effort is always sent (launch_effort is never nil): a spawn, a restart replay and a relaunch alike
    reqs = model_reqs ++ [H.set_effort(launch_effort(s))]

    for body <- reqs do
      res = Rpc.request_when_connected(m, sid, body, deadline)
      if H.kind(body) == :set_effort, do: log_effort(st, s, H.setting(body), origin, effort_outcome(res))
      note_unapplied(st, s, body, res)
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
      # a model jcode does not list: the session says so and keeps jcode's default, no silent switch
      {:error, why} ->
        model_note(st, s, why)
        []

      {:ok, {p, i}} ->
        if(i in [nil, ""], do: [], else: [H.set_model(H.model_spec(p, i))])
    end
  end

  defp note_unapplied(_st, _s, _body, :ok), do: :ok
  defp note_unapplied(_st, _s, _body, {:ok, _}), do: :ok

  defp note_unapplied(st, s, body, other) do
    note = "#{H.setting(body)} not applied: #{inspect(other, limit: 5)}"
    if H.kind(body) == :set_model, do: model_note(st, s, note), else: effort_note(st, s, note)
  end

  # the session row says why its model or effort is not the one asked for (and the log keeps it)
  @doc false
  def model_note(st, s, why), do: setting_note(st, s, "model", why)
  @doc false
  def effort_note(st, s, why), do: setting_note(st, s, "effort", why)

  # a reattached session (its jcode daemon kept running) gets its stored effort again: origin replay, logged.
  # The stored level is sent as it is, and a replacement is written back. A replacement needs a model: when jcode has
  # not reported one yet, the replay is skipped and jcode keeps the level it has, so no level is guessed.
  @doc false
  def replay_effort(st, s, off_once?) do
    deadline = System.monotonic_time(:millisecond) + Polianka.Config.get(:restore_model_wait_ms)
    model = session_model(st, s, deadline)
    s = adopt_effort(st, s, deadline)

    case replay_level(s["thinking"], model, off_once?) do
      :skip ->
        Logger.warning(
          "edge runtime: #{s["id"]} effort not replayed: stored #{inspect(s["thinking"])} needs a model jcode has not reported, its level is kept"
        )

        log_effort(st, Map.put(s, "model", model), nil, "replay", "skipped: model not reported")
        :ok

      {level, reason} ->
        # a replaced stored level is written back (the row shows the level that is sent) and published
        if reason do
          Logger.warning(
            "edge runtime: #{s["id"]} stored thinking #{inspect(s["thinking"])} on #{model} replaced by #{level} (#{reason})"
          )

          Runtime.update(st, s["id"], %{"thinking" => level})
          Runtime.publish(st, s, "session.status", %{"thinking" => level})
        end

        body = H.set_effort(Effort.wire(level))
        res = Rpc.request_when_connected(Runtime.mod(st), s["id"], body, deadline)
        log_effort(st, Map.put(s, "model", model), H.setting(body), "replay", effort_outcome(res))

        if match?({:error, _}, res),
          do: effort_note(st, s, "#{H.setting(body)} not applied: #{inspect(res, limit: 5)}"),
          else: :ok
    end
  end

  # what a reattached session is sent. A replacement needs the model: with no known model it is :skip, so no level is
  # guessed (before the fix, a stored off was sent as xhigh on an unknown model and as none on sonnet, on each reattach)
  @doc false
  def replay_level(stored, model, off_once?) do
    model = known_model(model)

    case replace_level(stored, model, off_once?) do
      {_level, nil} = sent -> sent
      _replaced when model == nil -> :skip
      replaced -> replaced
    end
  end

  defp replace_level("off", model, true) when model != nil, do: {Effort.planned(model), :off_once}
  defp replace_level(stored, model, _off_once?), do: Effort.resolve(stored, model)

  # The model a reattached session runs: the live report, else the stored one, else (stored model unknown) jcode is asked
  # (get_runtime_info, bounded) and the answer is stored, so the row knows its model from then on. Only a model is learned:
  # jcode's own effort is never stored. A known stored model is never overwritten by a report.
  @doc false
  def session_model(st, s, deadline) do
    m = Runtime.mod(st)
    live_model(m, s["id"]) || known_model(s["model"]) || learn_model(st, m, s, deadline)
  end

  defp learn_model(st, m, s, deadline) do
    with %{"model" => model} = info when is_binary(model) <- runtime_info(m, s, deadline),
         model when model != nil <- known_model(model) do
      spec = if is_binary(info["provider"]), do: H.model_spec(H.provider_key(info["provider"]), model), else: model
      Logger.warning("edge runtime: #{s["id"]} model was #{inspect(s["model"])}, jcode runs #{spec}: stored")
      Runtime.update(st, s["id"], %{"model" => spec})
      Runtime.publish(st, s, "session.status", %{"model" => spec})
      spec
    else
      _ -> nil
    end
  end

  # A row with no effort at all (nil or blank) takes the level jcode reports, once: jcode keeps the effort of its session,
  # so the row learns it and always knows it from then on. A stored level is never overwritten by a report. Returns the
  # row as it is now.
  defp adopt_effort(st, s, deadline) do
    if s["thinking"] in [nil, ""], do: adopt_reported(st, s, deadline), else: s
  end

  defp adopt_reported(st, s, deadline) do
    with %{"reasoning_effort" => reported} when is_binary(reported) <-
           runtime_info(Runtime.mod(st), s, deadline),
         level when level in @reported_levels <- from_wire(reported) do
      Logger.warning("edge runtime: #{s["id"]} had no effort, jcode runs #{level}: stored")
      Runtime.update(st, s["id"], %{"thinking" => level})
      Runtime.publish(st, s, "session.status", %{"thinking" => level})
      Map.put(s, "thinking", level)
    else
      _ -> s
    end
  end

  # jcode's answer to get_runtime_info (bounded wait), nil when it has none
  defp runtime_info(m, s, deadline) do
    deadline = min(deadline, System.monotonic_time(:millisecond) + @learn_wait_ms)

    with true <- function_exported?(m, :call, 3),
         {:ok, %{} = info} <- Rpc.call_when_connected(m, s["id"], %{req: "get_runtime_info"}, deadline, true) do
      info
    else
      _ -> nil
    end
  end

  # jcode reasoning effort -> polianka level (the reverse of Effort.wire: none is off)
  defp from_wire(effort), do: Effort.from_wire(effort)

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

  @doc false
  def settle_queued(st, s, kind) do
    Runtime.publish(st, s, "session.status", %{
      "status_detail" => "#{what_of(kind)} queued: applies once the session connects"
    })
  end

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

  # A model / thinking choice is recorded on the session (its next start runs it) and shown on its row at once:
  # a session that is not running (stopped, idle after a restart, not started yet) answers "applies next_start"
  # instead of refusing; a live one also gets the switch now.
  @doc false
  def record_choice(st, c, r, live) do
    sid = sid(c)

    case choice_for(row(st, sid) || %{}, r) do
      {:error, e} ->
        {err(e), st}

      {:ok, r} ->
        choice =
          reject_nil(%{"model" => (r["type"] == "set_model" && model_choice(r)) || nil, "thinking" => level_of(r)})

        case row(st, sid) do
          %{"status" => stt} = s when stt not in @live and choice != %{} ->
            st = Runtime.update(st, sid, choice)
            Runtime.publish(st, s, "session.status", choice)

            {ok(
               reject_nil(%{
                 "session" => sid,
                 "applies" => "next_start",
                 "model" => choice["model"],
                 "level" => choice["thinking"]
               })
             ), st}

          %{} when choice != %{} ->
            live.(Runtime.update(st, sid, choice), r)

          _ ->
            live.(st, r)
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
        {level, _} = Effort.resolve(s["thinking"], model)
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
