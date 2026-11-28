defmodule Polianka.Edge.Runtime.SettingsChange do
  @moduledoc """
  A change of one per-session setting (`Polianka.Settings`: Access, Pace, Plan) on a running edge.

    * **Pace / Plan** only change the session row, publish `session.settings_changed` and tell the
      session the new rules as a message. Nothing restarts.
    * **Access** goes through the declared-access path (`Sessions.set_access/6`), so the sandbox
      relaunch rules stay as they were: a widening needs confirmation (or an approved request), a
      narrowing applies at once, the sandbox is rebuilt at the end of the turn.

  Every change is an event naming who made it and by which route.
  """
  alias Polianka.Edge.Effects
  alias Polianka.Edge.Runtime
  alias Polianka.Edge.Runtime.{Launch, Prompts, Roots, Sessions}
  alias Polianka.Settings
  require Logger
  import Polianka.Edge.Runtime.Util

  @doc "`{reply, state}` for setting `setting` of session `sid` (row `s`) to `value`; `c` is the command."
  def change(st, sid, s, setting, value, c) do
    case Settings.check(setting, value) do
      {:ok, v} ->
        from = Settings.of_row(s)

        if v == from[setting] do
          {ok(%{"session" => sid, "setting" => setting, "settings" => from, "unchanged" => true}), st}
        else
          apply_change(st, s, setting, v, from, c)
        end

      {:error, msg} ->
        {err("set_settings: " <> msg), st}
    end
  end

  # pace and plan: the row and an event, no restart
  defp apply_change(st, s, setting, v, from, c) when setting in ["pace", "plan"] do
    sid = s["id"]
    chg = %{setting: setting, from: from, to: Map.put(from, setting, v)}
    st = Runtime.update(st, sid, %{"settings" => chg.to})
    publish(st, s, chg, c)
    tell(st, s, chg, [Settings.block_id(setting, v)], c)
    {ok(%{"session" => sid, "setting" => setting, "settings" => chg.to, "applies" => "now"}), st}
  end

  # access: the declared access follows the tags; sandbox rules as set_access
  defp apply_change(st, s, "access", tags, from, c) do
    declared = s["access"] || %{}
    new_declared = Settings.apply_access(declared, tags, s["settings_stash"] || %{})
    widens = PoliankaWeb.Actions.Access.widens(declared, new_declared)

    if widens != [] and c_confirm(c) != true and c["internal"] != true do
      reason = "confirm_needed: this widens access (restarts the session at the end of its turn)"
      {Map.put(err(reason), "widens", widens), st}
    else
      commit_access(st, s, %{setting: "access", from: from, to: Map.put(from, "access", tags)}, new_declared, widens, c)
    end
  end

  defp commit_access(st, s, chg, new_declared, widens, c) do
    sid = s["id"]
    tags = chg.to["access"]
    {reply, st} = Sessions.set_access(st, sid, s, new_declared, widens != [], c)
    st = Runtime.update(st, sid, %{"settings" => chg.to, "settings_stash" => new_stash(s, tags)})
    publish(st, s, chg, c)
    added = tags -- chg.from["access"]
    tell(st, s, chg, Enum.map(added, &Settings.block_id("access", &1)), c)
    {Map.merge(reply, %{"setting" => "access", "settings" => chg.to}), st}
  end

  # data paths removed with the `data` tag are kept aside so adding it back restores them
  defp new_stash(s, tags) do
    stash = Map.drop(s["settings_stash"] || %{}, ["data_write"])
    if "data" in tags, do: stash, else: Map.merge(stash, Settings.data_stash(s["access"] || %{}, tags))
  end

  defp c_confirm(c), do: (c["args"] || %{})["confirm_widen"] || c["confirm_widen"]

  defp publish(st, s, %{setting: setting, from: from, to: to}, c) do
    sid = s["id"]
    by = c["actor"] || "human"

    Effects.publish(st, s, "session.settings_changed", %{
      "node" => sid,
      "setting" => setting,
      "from" => from[setting],
      "to" => to[setting],
      "settings" => to,
      "by" => by,
      "via" => c["via"],
      "why" => (c["args"] || %{})["why"],
      "takeaway" =>
        "#{s["name"] || sid}: #{String.capitalize(setting)} #{Settings.label(setting, from[setting])} -> #{Settings.label(setting, to[setting])} (#{by})"
    })
  end

  # the session reads the new rules as a message, not as a restart
  defp tell(st, s, chg, ids, c) do
    sid = s["id"]

    if Roots.live?(st, sid) do
      Effects.deliver_message(st, sid, message(st, s, chg, ids, c))
    end

    :ok
  end

  @doc false
  def message(st, s, %{setting: setting, from: from, to: to}, ids, c) do
    by = c["actor"] || "Lili"
    by = if by in ["human", "lili"], do: "Lili", else: by
    old = Settings.label(setting, from[setting])
    new = Settings.label(setting, to[setting])
    name = String.capitalize(setting)

    head =
      "[polianka.settings] #{by} changed your #{name} from #{old} to #{new}." <>
        case setting do
          "access" -> " Your sandbox is rebuilt at the end of this turn; the rules below apply from now on."
          _ -> " It applies now; nothing restarts."
        end

    meaning =
      for v <- List.wrap(to[setting]), v in Settings.values(setting), Settings.meaning(setting, v) != "" do
        "- #{name} #{v}: #{Settings.meaning(setting, v)}"
      end

    text = block_text(st, s, ids)
    Enum.join([head] ++ meaning ++ if(text == "", do: [], else: ["", text]), "\n")
  end

  defp block_text(_st, _s, []), do: ""

  defp block_text(st, s, ids) do
    with view when is_map(view) <- Launch.prompt_view_sync(st, s),
         text when is_binary(text) <- Prompts.blocks_text(view, s["id"], ids, List.wrap(st.o)) do
      text
    else
      _ -> ""
    end
  rescue
    e ->
      Logger.warning("settings: no rule text for #{s["id"]}: #{Exception.message(e)}")
      ""
  end
end
