defmodule Polianka.Actions.Grants do
  @moduledoc false
  # Standing grants of the actions runtime: lookup, use, creation and their wording.
  import Polianka.Actions.Ctx
  alias Polianka.Actions.Decl

  @any_action "*"

  # grants dep: arity 1 gets the topic (so one topic's grants never cover another's), arity 0 the legacy list
  defp grants(st) do
    case st.deps[:grants] do
      f when is_function(f, 1) -> call(st, :grants, [Map.get(st, :topic)])
      _ -> call(st, :grants, [])
    end
  end

  def find_grant(st, name, values, mode, sid) do
    Enum.find_value(grants(st) || [], fn g ->
      f = g["fields"] || %{}
      used = st.grant_uses[g["id"]] || 0
      f = if f["max_uses"] != nil, do: Map.put(f, "uses_left", to_num(f["max_uses"]) - used), else: f
      if Decl.grant_covers?(Map.put(g, "fields", f), name, values, mode, sid, now(st)), do: g["id"]
    end)
  end

  def use_grant(st, id, sid, summary) do
    uses = (st.grant_uses[id] || 0) + 1
    st = %{st | grant_uses: Map.put(st.grant_uses, id, uses)} |> save()
    cls = Decl.grant_class()
    f = Enum.find_value(grants(st) || [], %{}, fn g -> if g["id"] == id, do: g["fields"] || %{} end)
    any? = @any_action in (get_in(f, ["scope", "actions"]) || [])
    name = grant_user_name(st, sid)

    emit(
      st,
      "grant.changed",
      sid,
      %{
        "op" => "used",
        "grant" => id,
        "policy" => id,
        "class" => cls,
        "d12_class" => cls,
        "uses" => uses,
        "node" => sid,
        "cmd_excerpt" => summary,
        "why" => use_why(any?, name, summary, id, f),
        "unsupervised" => any?
      },
      String.slice(
        if(any?, do: "#{name} ran #{summary} unsupervised (grant #{id})", else: "grant #{id} used: #{summary}"),
        0,
        120
      )
    )

    st
  end

  defp grant_user_name(st, sid) do
    case who(st, sid) do
      %{name: n} -> n
      _ -> sid
    end
  end

  # a wildcard grant is "run actions without a tap": the audit line says so (its Undo revokes the grant)
  defp use_why(true, name, summary, id, f) do
    "#{name} ran #{summary} unsupervised under the all-actions grant #{id}#{if f["expires_at"], do: " (until #{f["expires_at"]})"}"
  end

  defp use_why(false, name, summary, id, _f), do: "#{name} ran #{summary} under grant #{id}"

  def grant_scope_of(decl, values) do
    enums = for {n, s} <- decl.args, is_list(s["enum"]), Map.has_key?(values, n), into: %{}, do: {n, [values[n]]}
    if enums == %{}, do: %{"actions" => [decl.name]}, else: %{"actions" => [decl.name], "args" => enums}
  end

  @doc "grants.ts describeGrant for topic_action."
  def describe_grant(scope) do
    args = (scope["args"] || %{}) |> Enum.sort() |> Enum.map_join(" ", fn {k, v} -> "#{k}=#{Enum.join(v, "|")}" end)
    acts = Enum.join(scope["actions"] || [], ", ")

    if @any_action in (scope["actions"] || []),
      do: "run any action without asking",
      else: "run #{if acts == "", do: "an action", else: acts}#{if args != "", do: " (#{args})"}"
  end

  # duration and breadth of an "always allow" option: {when, all_actions?}
  def grant_opt("grant_session"), do: {"session", false}
  def grant_opt("grant_24h"), do: {"24h", false}
  def grant_opt("grant_topic"), do: {"topic", false}
  def grant_opt("grant_all_24h"), do: {"24h", true}
  def grant_opt("grant_all_7d"), do: {"7d", true}
  def grant_opt("grant_all_topic"), do: {"topic", true}
  def grant_opt(_), do: nil

  def when_text("session"), do: "this session"
  def when_text(_), do: "this topic, until revoked"

  # grants have no expiry: they last until Lili revokes them (the old 24 h / 7 d answers are still
  # accepted from cards that are already open, and now also mean "this topic")
  defp when_expiry(_, _), do: nil

  def create_grant(st, decl, values, mode, ask_id, wh, sid, all? \\ false) do
    attrs =
      if wh == nil do
        scope = %{"actions" => [decl.name]} |> then(&if(mode, do: Map.put(&1, "modes", [mode]), else: &1))
        scope = if values == %{}, do: scope, else: Map.put(scope, "args", Map.new(values, fn {k, x} -> {k, [x]} end))

        %{
          "cls" => Decl.grant_class(),
          "scope" => scope,
          "when" => nil,
          "note" => trunc("action grant: #{decl.name} #{JSON.encode!(values)} (#{mode || "any"}, until revoked)", 300),
          "ask" => ask_id,
          "via" => "card"
        }
      else
        scope = if all?, do: %{"actions" => [@any_action]}, else: grant_scope_of(decl, values)

        %{
          "cls" => Decl.grant_class(),
          "scope" => scope,
          "when" => wh,
          "session" => sid,
          "ask" => ask_id,
          "via" => "card",
          "allows" => describe_grant(scope),
          "expires_at" => when_expiry(wh, st)
        }
      end

    attrs = if Map.get(st, :topic), do: Map.put(attrs, "topic", st.topic), else: attrs

    try do
      call(st, :create_grant, [attrs])
    rescue
      e ->
        call(st, :log, ["action grant: #{Exception.message(e)}"])
        nil
    end
  end

  # what the "approved" message says about the grant the answer created
  def grant_note(opt, wh, all?, grant_id, decl, values) do
    cond do
      opt == "approve_grant" ->
        " and created a 30-day grant for it"

      wh ->
        " and created a standing grant#{if grant_id, do: " #{grant_id}"} (#{when_text(wh)}): #{describe_grant(if all?, do: %{"actions" => [@any_action]}, else: grant_scope_of(decl, values))}"

      true ->
        ""
    end
  end
end
