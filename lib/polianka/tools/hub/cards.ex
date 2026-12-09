defmodule Polianka.Tools.Hub.Cards do
  @moduledoc """
  The table card tools: `hub_brief`, `hub_approach`, `hub_picture`, `hub_choice`. Each writes
  `card.*` events for the calling session (folded by `Polianka.Projection.Cards`). Text fields
  must be strings; a map, list or number where text belongs is refused, never coerced.
  """
  import Polianka.Tools.Hub.Common

  @approach ~w(trying how ruled_out next)

  def hub_brief(a, ctx) do
    with {:ok, text} <- text(a, "text", 600, "hub_brief", true),
         {:ok, why} <- text(a, "why", 200, "hub_brief", false) do
      p = %{"sid" => ctx.session, "text" => text, "why" => why, "by" => "agent"}
      ok([ev(ctx, 0, "card.brief_set", p)], "Brief set on your card.", %{})
    end
  end

  def hub_approach(a, ctx) do
    with {:ok, set} <- approach(a),
         {:ok, sw} <- switch(a["switch"]),
         {:ok, rel} <- related(a["related"]) do
      evs =
        [
          set != %{} && {"card.approach_set", Map.put(set, "sid", ctx.session)},
          sw && {"card.approach_switched", Map.put(sw, "sid", ctx.session)},
          rel && {"card.related_set", %{"sid" => ctx.session, "related" => rel}}
        ]
        |> Enum.filter(& &1)
        |> Enum.with_index()
        |> Enum.map(fn {{type, p}, i} -> ev(ctx, i, type, p) end)

      if evs == [],
        do: {:error, "hub_approach: nothing to set (give trying, how, ruled_out, next, switch or related)"},
        else: ok(evs, "Approach updated on your card" <> if(sw, do: " (switch recorded).", else: "."), %{})
    end
  end

  def hub_picture(a, ctx) do
    with {:ok, cap} <- text(a, "caption", 200, "hub_picture", false) do
      case is_binary(a["path"]) && a["picture"] do
        %{"kind" => "image", "blob" => "sha256:" <> _ = blob} = pic ->
          p = %{"sid" => ctx.session, "blob" => blob, "caption" => cap, "mime" => pic["mime"]}
          ok([ev(ctx, 0, "card.picture_set", p)], "Picture set on your card.", %{"blob" => blob})

        %{"kind" => "image"} ->
          {:error, "hub_picture: the image could not be stored (no blob); nothing was set"}

        %{} ->
          {:error, "hub_picture: path must be an image (png, jpg, gif, webp, svg)"}

        _ ->
          {:error, "hub_picture: path is required (an image file)"}
      end
    end
  end

  def hub_choice(a, ctx) do
    with {:ok, text} <- text(a, "text", 200, "hub_choice", true),
         {:ok, why} <- text(a, "why", 300, "hub_choice", false),
         {:ok, opts} <- options(a["options"]),
         {:ok, chosen} <- text(a, "chosen", 120, "hub_choice", true),
         :ok <- if(chosen in opts, do: :ok, else: {:error, "hub_choice: chosen must be one of options"}) do
      cid = oid(ctx, "ch")
      p = %{"sid" => ctx.session, "cid" => cid, "text" => text, "options" => opts, "chosen" => chosen, "why" => why}
      ok([ev(ctx, 0, "card.choice_added", p)], "Choice recorded on your card.", %{"choice_id" => cid})
    end
  end

  # nil/absent is allowed unless required; anything that is not a string is refused
  defp text(a, k, max, tool, req) do
    case a[k] do
      nil when not req -> {:ok, nil}
      s when is_binary(s) -> clean(s, k, max, tool, req)
      nil -> {:error, "#{tool}: #{k} is required"}
      _ -> {:error, "#{tool}: #{k} must be text"}
    end
  end

  defp clean(s, k, max, tool, req) do
    t = s |> String.replace(~r/\s+/, " ") |> String.trim()

    cond do
      t == "" and req -> {:error, "#{tool}: #{k} is required"}
      t == "" -> {:ok, nil}
      String.length(t) > max -> {:error, "#{tool}: #{k} is #{String.length(t)} chars; keep it to #{max}"}
      true -> {:ok, t}
    end
  end

  defp approach(a) do
    Enum.reduce_while(@approach, {:ok, %{}}, fn k, {:ok, acc} ->
      case text(a, k, 300, "hub_approach", false) do
        {:ok, nil} -> {:cont, {:ok, acc}}
        {:ok, v} -> {:cont, {:ok, Map.put(acc, k, v)}}
        e -> {:halt, e}
      end
    end)
  end

  defp switch(nil), do: {:ok, nil}

  defp switch(%{} = sw) do
    with {:ok, was} <- text(sw, "was", 200, "hub_approach switch", true),
         {:ok, now} <- text(sw, "now", 200, "hub_approach switch", true),
         {:ok, why} <- text(sw, "why", 300, "hub_approach switch", true),
         do: {:ok, %{"was" => was, "now" => now, "why" => why}}
  end

  defp switch(_), do: {:error, "hub_approach: switch must be {was, now, why}"}

  defp related(nil), do: {:ok, nil}

  defp related(l) when is_list(l) and length(l) <= 12 do
    if Enum.all?(l, &(is_binary(&1) and String.trim(&1) != "" and String.length(&1) <= 80)),
      do: {:ok, l |> Enum.map(&String.trim/1) |> Enum.uniq()},
      else: {:error, "hub_approach: related must be session names or ids (text)"}
  end

  defp related(_), do: {:error, "hub_approach: related must be a list of up to 12 session names"}

  defp options(l) when is_list(l) and length(l) in 2..5 do
    Enum.reduce_while(l, {:ok, []}, fn o, {:ok, acc} ->
      case clean_opt(o) do
        {:ok, t} -> {:cont, {:ok, acc ++ [t]}}
        e -> {:halt, e}
      end
    end)
    |> case do
      {:ok, opts} ->
        if length(Enum.uniq(opts)) == length(opts), do: {:ok, opts}, else: {:error, "hub_choice: options repeat"}

      e ->
        e
    end
  end

  defp options(_), do: {:error, "hub_choice: options must be a list of 2-5 short texts"}

  defp clean_opt(o) when is_binary(o), do: clean(o, "options", 120, "hub_choice", true)
  defp clean_opt(_), do: {:error, "hub_choice: options must be text"}
end
