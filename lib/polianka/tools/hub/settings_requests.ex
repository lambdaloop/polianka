defmodule Polianka.Tools.Hub.SettingsRequests do
  @moduledoc """
  `hub_access_request` for Pace / Plan: a session asks to change its own settings and the card goes
  to Lili. (Access changes keep the sandbox path in `AccessRequests`.)
  """

  alias Polianka.Projection.Db
  alias Polianka.Settings
  alias Polianka.Tools.Hub.AccessRequests
  import Polianka.Tools.Hub.Common

  @options [
    %{"id" => "allow", "label" => "Allow", "description" => "changed now; the session keeps running"},
    %{"id" => "deny", "label" => "Deny", "description" => "the session is told no and continues as it is"}
  ]

  # Pace / Plan are not sandbox access: a change of either is a card of its own (op "settings"); on
  # Allow the edge runs set_settings, so the session keeps running (no restart)
  def keys?(a), do: is_map(a["add"]) and Enum.any?(~w(pace plan), &Map.has_key?(a["add"], &1))

  def request(a, ctx, me, reason) do
    add = a["add"]
    others = Map.keys(add) -- ~w(pace plan)
    cur = Settings.of_row(me)

    checked =
      for k <- ~w(pace plan), Map.has_key?(add, k) do
        case Settings.check(k, add[k]) do
          {:ok, v} -> {k, v}
          {:error, e} -> {:error, e}
        end
      end

    changes = Enum.filter(checked, fn {k, v} -> k != :error and cur[k] != v end)

    cond do
      others != [] ->
        {:error,
         "hub_access_request: ask for pace / plan on their own (#{Enum.join(others, ", ")} is access: send it as a separate request)"}

      (bad = Enum.find(checked, &match?({:error, _}, &1))) != nil ->
        {:error, "hub_access_request: #{elem(bad, 1)}"}

      changes == [] ->
        ok([], "Your Pace and Plan already are what you asked for; nothing to request.", %{"noop" => true})

      true ->
        card_or_open(a, ctx, me, {cur, changes}, reason)
    end
  end

  defp card_or_open(a, ctx, me, {cur, changes}, reason) do
    case open_card(ctx, Map.new(changes)) do
      nil -> card(a, ctx, me, cur, changes, reason)
      open -> duplicate(ctx, open)
    end
  end

  defp duplicate(ctx, open) do
    ok(
      [],
      "Settings request #{open["id"]} already asks for this and #{AccessRequests.where_card(ctx)}; wait for the answer.",
      %{"ask" => open["id"], "duplicate" => true}
    )
  end

  # an identical request of this session whose card is still pending is reused, not asked again
  defp open_card(ctx, changes) do
    Db.first(
      ctx.proj,
      "asks",
      &(&1["status"] == "open" and &1["session"] == ctx.session and &1["access"]["op"] == "settings" and
          &1["access"]["changes"] == changes)
    )
  end

  defp card(a, ctx, me, cur, changes, reason) do
    id = oid(ctx, "a")
    name = me["name"] || ctx.session
    lines = for {k, v} <- changes, do: "#{String.capitalize(k)}: #{cur[k]} → #{v}"
    meanwhile = if is_binary(a["meanwhile"]) and String.trim(a["meanwhile"]) != "", do: String.trim(a["meanwhile"])

    ask = %{
      "id" => id,
      "node" => ctx.session,
      "session" => ctx.session,
      "status" => "open",
      "created_at" => ctx.ts,
      "kind" => "question",
      "takeaway" => "#{name} asks to change its #{Enum.join(lines, ", ")}",
      "body" => "**#{name}** asks to change: #{Enum.join(lines, " · ")}\n\nWhy: #{reason}",
      "options" => @options,
      "blocking" => meanwhile == nil,
      "meanwhile" => meanwhile || "nothing else: waiting for this",
      "allow_free_text" => false,
      "irreversible_class" => "access",
      "auto_assume" => false,
      "access" => card_access(ctx, me, name, {changes, lines}, {reason, meanwhile})
    }

    ask = AccessRequests.route_to_manager(ask, ctx)

    ok(
      [ev(ctx, 0, "ask.created", ask, ask["takeaway"])],
      "Settings request #{id} (#{Enum.join(lines, ", ")}) #{AccessRequests.where_card(ctx)}; wait for the answer.",
      %{"ask" => id}
    )
  end

  defp card_access(ctx, me, name, {changes, lines}, {reason, meanwhile}) do
    %{
      "op" => "settings",
      "session" => ctx.session,
      "session_name" => name,
      "mode" => me["mode"],
      "settings" => Polianka.Settings.of_row(me),
      "role" => me["role"],
      "changes" => Map.new(changes),
      "lines" => lines,
      "why" => reason,
      "meanwhile" => meanwhile
    }
  end
end
