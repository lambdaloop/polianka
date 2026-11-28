defmodule Polianka.Edge.Commands.Autonomy do
  @moduledoc "Pure part of `set_autonomy` (step 10): validation and the events a session-level change publishes."
  # credo:disable-for-this-file Credo.Check.Readability.MaxLineLength
  # credo:disable-for-this-file Credo.Check.Refactor.CyclomaticComplexity
  # credo:disable-for-this-file Credo.Check.Refactor.ABCSize
  # credo:disable-for-this-file Credo.Check.Refactor.Nesting
  # credo:disable-for-this-file Credo.Check.Refactor.FunctionArity
  # credo:disable-for-this-file Credo.Check.Readability.WithSingleClause
  # credo:disable-for-this-file Credo.Check.Refactor.CondStatements
  # credo:disable-for-this-file Credo.Check.Refactor.MatchInCondition
  # credo:disable-for-this-file Credo.Check.Readability.PreferImplicitTry
  alias Polianka.Edge.Commands.Autonomy
  alias Polianka.Edge.Commands.Lifecycle
  alias Polianka.Edge.Effects
  import Polianka.Edge.Runtime.Mirror
  import Polianka.Edge.Runtime.Util
  alias Polianka.Edge.Runtime
  alias Polianka.Edge.Runtime.Sessions
  @live ~w(starting live)

  @levels [nil, "hold", "ask", "assume"]

  @doc "`{:topic, topic, level}`, `{:session, node, level}` or `{:error, message}`; the caller checks the session exists."
  @spec plan(map, String.t() | nil) :: tuple
  def plan(c, sid) do
    a = Map.merge(c["args"] || %{}, Map.take(c, ~w(level)))
    node = if Map.has_key?(a, "node"), do: a["node"], else: sid
    lv = a["level"]
    topic = c["topic"] || a["topic"]

    cond do
      lv not in @levels -> {:error, "set_autonomy: level must be hold, ask, assume or null"}
      node != nil -> {:session, node, lv}
      is_binary(topic) -> {:topic, topic, lv}
      true -> {:error, "set_autonomy: topic required for a topic level"}
    end
  end

  @doc "`[{type, payload}]` published for a session whose level went `from` -> `to` (effective `eff`)."
  @spec session_events(map, String.t(), term, term, String.t()) :: [{String.t(), map}]
  def session_events(c, node, from, to, eff) do
    base = [
      {"session.status", %{"autonomy_effective" => eff}},
      {"autonomy.changed",
       %{
         "node" => node,
         "scope" => "session",
         "from" => from,
         "to" => to,
         "effective" => eff,
         "actor" => c["actor"],
         "via" => c["via"]
       }}
    ]

    if to == "hold",
      do:
        base ++
          [
            {"control.applied",
             %{
               "cmd" => c["cmd_id"] || c["id"],
               "op" => "hold",
               "node" => node,
               "affected" => [node],
               "initiator" => c["actor"]
             }}
          ],
      else: base
  end

  @doc "Topics that have autonomy state (a level or a pause_all record)."
  @spec topics(map) :: [String.t()]
  def topics(auto), do: Enum.sort(Enum.uniq(Map.keys(auto["topics"] || %{}) ++ Map.keys(auto["pause_all"] || %{})))

  @doc "The per-topic persistence key."
  @spec key(String.t()) :: String.t()
  def key(topic), do: "autonomy:" <> topic

  @doc "One topic's slice of the autonomy map: its level and pause_all record (nil parts dropped)."
  @spec slice(map, String.t()) :: map
  def slice(auto, topic) do
    parts = [{"level", get_in(auto, ["topics", topic])}, {"pause_all", get_in(auto, ["pause_all", topic])}]
    for {k, v} <- parts, v != nil, into: %{}, do: {k, v}
  end

  @doc "Puts per-topic slices over the legacy blob (slices win)."
  @spec merge(map, %{String.t() => map}) :: map
  def merge(blob, slices) do
    Enum.reduce(slices, blob, fn {topic, sl}, acc ->
      acc
      |> put_part("topics", topic, sl["level"])
      |> put_part("pause_all", topic, sl["pause_all"])
    end)
  end

  defp put_part(acc, _, _, nil), do: acc
  defp put_part(acc, part, topic, v), do: Map.update(acc, part, %{topic => v}, &Map.put(&1, topic, v))

  @doc "Every op this family owns."
  @spec ops() :: [String.t()]
  def ops, do: ["pause_all", "set_autonomy", "set_mode"]

  @doc "Apply the command (its `op` is one of `ops/0`) to the runtime state: `{reply, state}`."
  @spec apply(map, map) :: {map, map}
  def apply(%{"op" => "pause_all"} = c, st), do: do_pause_all("pause_all", c, st)
  def apply(%{"op" => "set_autonomy"} = c, st), do: do_set_autonomy("set_autonomy", c, st)
  def apply(%{"op" => "set_mode"} = c, st), do: do_set_mode("set_mode", c, st)

  defp do_pause_all("pause_all", c, st) do
    topic = Lifecycle.topic(c, rows(st), sid(c))
    resume? = Lifecycle.flag?(c, "resume")
    pa = get_in(st.autonomy, ["pause_all", topic || ""])

    cond do
      not is_binary(topic) -> {err("pause_all: topic required"), st}
      resume? and pa == nil -> {err("pause_all: no pause_all in effect"), st}
      resume? -> resume_pause_all(st, c, topic, pa)
      true -> start_pause_all(st, c, topic)
    end
  end

  defp resume_pause_all(st, c, topic, pa) do
    st = Sessions.set_topic_autonomy(st, topic, pa["prev"], c, "pause all undone")
    st = %{st | autonomy: Map.update(st.autonomy, "pause_all", %{}, &Map.delete(&1, topic))}
    Sessions.save_autonomy(st)

    {st, resumed} = Enum.reduce(pa["set"] || [], {st, []}, &resume_paused/2)

    {ok(%{"topic" => topic, "resumed" => Enum.reverse(resumed)}), st}
  end

  defp resume_paused(sid, {st, acc}) do
    case row(st, sid) do
      %{"status" => "paused", "paused_by_pause_all" => true} = s ->
        {_, st} =
          Sessions.do_resume(
            sid,
            Map.delete(s, "paused_by_pause_all"),
            Runtime.update(st, sid, %{"paused_by_pause_all" => false})
          )

        {st, [sid | acc]}

      _ ->
        {st, acc}
    end
  end

  defp start_pause_all(st, c, topic) do
    set = Lifecycle.pause_all_set(rows(st), topic, @live)
    saved = get_in(st.autonomy, ["pause_all", topic])
    # a second pause_all keeps what the first one saved: its previous setting and its sessions
    prev = if saved, do: saved["prev"], else: get_in(st.autonomy, ["topics", topic])
    set = if saved, do: Enum.uniq((saved["set"] || []) ++ set), else: set
    st = Enum.reduce(set, st, &Sessions.pause_one(&2, &1, "pause_all", c, %{"paused_by_pause_all" => true}))
    st = Sessions.set_topic_autonomy(st, topic, "hold", c, "pause all")

    st = %{
      st
      | autonomy:
          Map.update(
            st.autonomy,
            "pause_all",
            %{topic => %{"set" => set, "prev" => prev}},
            &Map.put(&1, topic, %{"set" => set, "prev" => prev})
          )
    }

    Sessions.save_autonomy(st)

    Effects.publish(
      st,
      %{"id" => topic, "topic" => topic},
      "control.applied",
      Lifecycle.control_applied(c, "pause_all", nil, set)
    )

    {ok(%{"topic" => topic, "affected" => set}), st}
  end

  # autonomy hold | ask | assume | nil (inherit), per session (node) or per topic (node nil);
  # a held session's agent deliveries wait and go out when the hold ends
  defp do_set_autonomy("set_autonomy", c, st) do
    case Autonomy.plan(c, sid(c)) do
      {:error, msg} ->
        {err(msg), st}

      {:topic, topic, lv} ->
        st = Sessions.set_topic_autonomy(st, topic, lv, c, nil)
        Sessions.publish_topic_autonomy(st, topic)
        {ok(%{"topic" => topic, "level" => lv, "effective" => lv || "assume"}), Sessions.flush_topic(st, topic)}

      {:session, node, lv} ->
        set_session_autonomy(st, c, node, lv, row(st, node))
    end
  end

  defp set_session_autonomy(st, _c, node, _lv, nil), do: {err("set_autonomy: unknown session #{inspect(node)}"), st}
  defp set_session_autonomy(st, c, node, lv, _row), do: Sessions.set_session_autonomy(st, c, node, lv)

  # R20 (legacy): the old "mode" switch from the web. A preset name now means its three settings: each
  # that differs is applied as a settings change (Pace and Plan at once, Access as the access editor does)
  defp do_set_mode("set_mode", c, st) do
    sid = sid(c)
    mode = get_in(c, ["args", "mode"]) || c["mode"] || get_in(c, ["args", "preset"])

    case row(st, sid) do
      nil ->
        {err("set_mode: unknown session #{inspect(sid)}"), st}

      _ when not is_binary(mode) or mode == "" ->
        {err("set_mode: preset required"), st}

      s ->
        case Polianka.Settings.preset(mode) do
          nil -> {err("set_mode: unknown preset #{inspect(mode)}"), st}
          preset -> apply_preset(st, sid, s, mode, preset, c)
        end
    end
  end

  defp apply_preset(st, sid, s, mode, preset, c) do
    Enum.reduce_while(Polianka.Settings.setting_names(), {nil, st}, fn setting, {_, st} ->
      cur = row(st, sid) || s

      case Polianka.Edge.Runtime.SettingsChange.change(st, sid, cur, setting, preset[setting], c) do
        {%{"accepted" => false} = reply, st} -> {:halt, {reply, st}}
        {reply, st} -> {:cont, {reply, st}}
      end
    end)
    |> case do
      {%{"accepted" => false} = reply, st} ->
        {reply, st}

      {reply, st} ->
        {ok(%{"session" => sid, "mode" => mode, "settings" => reply["settings"] || preset}), st}
    end
  end
end
