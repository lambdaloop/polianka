defmodule PoliankaWeb.TableLive.Card do
  @moduledoc """
  What a table card shows from its session's `session_cards` row, pure: the approach (trying / next /
  ruled out), the brief and its changes, the choices made for Lili, related sessions, the approach
  switches (the knots on its string) and its pictures over time (for the time slider).

  Rows come from the projection as string-keyed maps; anything of the wrong shape is dropped, never raised.
  """
  alias PoliankaWeb.Components.Data

  @empty %{
    trying: nil,
    next: nil,
    ruled_out: nil,
    brief: nil,
    changes: [],
    choices: [],
    related: [],
    knots: [],
    pics: []
  }

  @doc "The card data of `row` (nil for a session without one); `names` maps session ids to names."
  def data(nil, _names), do: @empty

  def data(row, names) when is_map(row) do
    a = map(Data.g(row, :approach))

    %{
      trying: text(a["trying"]),
      next: text(a["next"]),
      ruled_out: text(a["ruled_out"]),
      brief: text(Data.g(row, :brief)),
      changes: changes(list(Data.g(row, :briefs))),
      choices: for(c <- list(Data.g(row, :choices)), x = choice(c), do: x),
      related: related(list(Data.g(row, :related)), names),
      knots: for(s <- list(Data.g(row, :switches)), is_map(s), x = knot(s), do: x) |> Enum.reverse(),
      pics: pics(row)
    }
  end

  def data(_, _), do: @empty

  @doc "The session's current own picture url (480px thumbnail), or nil."
  def pic(%{pics: [%{u: u} | _]}), do: u
  def pic(_), do: nil

  @doc "Milliseconds since the epoch of an ISO 8601 time or an epoch number (s or ms); nil when unreadable."
  def ms(n) when is_integer(n) and n > 100_000_000_000, do: n
  def ms(n) when is_integer(n) and n > 0, do: n * 1000
  def ms(n) when is_float(n) and n > 0, do: ms(trunc(n))

  def ms(s) when is_binary(s) do
    case DateTime.from_iso8601(s) do
      {:ok, dt, _} -> DateTime.to_unix(dt, :millisecond)
      _ -> nil
    end
  end

  def ms(_), do: nil

  # brief changes, newest first: who, the brief before and after, why
  defp changes(briefs) do
    briefs = Enum.filter(briefs, &(is_map(&1) and text(&1["text"])))

    briefs
    |> Enum.zip(Enum.drop(briefs, 1) ++ [nil])
    |> Enum.map(fn {b, older} ->
      %{by: text(b["by"]) || "agent", was: older && older["text"], now: b["text"], why: text(b["why"]), at: ms(b["at"])}
    end)
  end

  defp choice(c) when is_map(c) do
    opts = c["options"] |> list() |> Enum.filter(&is_binary/1)
    picked = map(c["picked"])["option"]

    if text(c["cid"]) && text(c["text"]) && opts != [] do
      %{
        cid: c["cid"],
        text: c["text"],
        options: opts,
        chosen: picked || c["chosen"],
        by_lili: is_binary(picked),
        why: text(c["why"])
      }
    end
  end

  defp choice(_), do: nil

  defp related(ids, names) do
    for id <- ids, is_binary(id), do: %{key: "s:" <> id, name: Map.get(names, id, id), here: Map.has_key?(names, id)}
  end

  defp knot(s) do
    if text(s["now"]), do: %{was: text(s["was"]), now: s["now"], why: text(s["why"]), at: ms(s["at"])}
  end

  # the current picture first, then the earlier ones; each with the time it was set
  defp pics(row) do
    all = [Data.g(row, :picture) | list(Data.g(row, :pictures))]

    for p <- all, is_map(p), u = url(p["blob"]), do: %{u: u, at: ms(p["at"])}
  end

  defp url("sha256:" <> h) when byte_size(h) == 64 do
    if h =~ ~r/\A[0-9a-f]{64}\z/, do: "/blob/" <> h <> "/d/thumb480"
  end

  defp url(_), do: nil

  defp text(s) when is_binary(s), do: if(String.trim(s) == "", do: nil, else: s)
  defp text(_), do: nil
  defp list(l) when is_list(l), do: l
  defp list(_), do: []
  defp map(m) when is_map(m), do: m
  defp map(_), do: %{}
end
