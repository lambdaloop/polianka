defmodule PoliankaWeb.CardPop do
  @moduledoc """
  The report page's full-card popup on chat pages (manager chat, session transcripts): a click on an
  inline result, milestone or report card opens it, ←/→ pages through the page's cards, Esc closes.

  Glue in a LiveView: `on_mount PoliankaWeb.CardPop` and `<PoliankaWeb.CardPop.popup cards={@cards} pop={@card_pop} extra={@card_extra} here={@card_here} />`.
  The sequence is the page's inline cards (`Timeline.cards`: `:item` and `:report`) in time order.
  Any other claim or post id (outside the loaded window, a muted "claim narrowed" or update line, a
  page with no inline cards) is read by `PoliankaWeb.ClaimLookup` in the page's topic (`@tid`, or
  `phx-value-t`) and joins the sequence.
  A claim with versions shows one pill per version ("here" marks the chat card's version, `@card_here`,
  "latest" the newest); a pill, Latest › or ↑/↓ opens that version (`pop` with `vp`, which keeps "here").
  Its Pick (`pick_version`) is Lili's pick (`Actions.pick_version`); the popup shows it at once.
  A report that is a transcript entry (manager chat `polianka.report`) is found by its session and
  time (`phx-value-s`, `phx-value-at`) and shown on its own.
  """
  use Phoenix.Component
  import Phoenix.LiveView
  alias Phoenix.LiveView.JS
  alias PoliankaWeb.ClaimLookup
  alias PoliankaWeb.ReportLive.Components, as: C

  def on_mount(:default, _params, _session, socket) do
    socket = assign(socket, card_pop: nil, card_extra: nil, card_here: nil)
    {:cont, attach_hook(socket, :card_pop, :handle_event, &event/3)}
  end

  @doc "Feed items of the page's inline cards, oldest first."
  def seq(cards, extra \\ nil) do
    items =
      for c <- List.wrap(cards), it = item(c), it != nil, do: it

    (List.wrap(extra) ++ items) |> Enum.uniq_by(& &1.id) |> Enum.sort_by(&{&1.at, &1.id})
  end

  defp item(%{_card: :item, row: it}) when is_map(it), do: it
  defp item(%{_card: :report, row: r}) when is_map(r), do: PoliankaWeb.ReportCard.item(r)
  defp item(_), do: nil

  @doc false
  def event("pop", %{"id" => id} = p, s) do
    s = if p["vp"] in [nil, ""], do: assign(s, card_here: id), else: s
    open(id, p, s)
  end

  def event("pick_version", %{"id" => rid, "v" => v}, s), do: pick(rid, v, s)

  def event("popclose", _, s), do: {:halt, assign(s, card_pop: nil)}
  def event("popnav", %{"d" => d}, s), do: {:halt, step(s, if(d in ["-1", -1], do: -1, else: 1))}

  def event("popkey", %{"key" => k}, s) do
    cond do
      s.assigns[:card_pop] == nil -> {:halt, s}
      k in ["ArrowRight", "j"] -> {:halt, step(s, 1)}
      k in ["ArrowLeft", "k"] -> {:halt, step(s, -1)}
      k in ["ArrowUp", "ArrowDown"] -> version_step(s, if(k == "ArrowUp", do: 1, else: -1))
      k == "Escape" -> {:halt, assign(s, card_pop: nil)}
      true -> {:halt, s}
    end
  end

  def event(_, _, s), do: {:cont, s}

  defp open(id, p, s) do
    a = s.assigns

    cond do
      Enum.any?(seq(a[:cards], a[:card_extra]), &(&1.id == id)) ->
        {:halt, assign(s, card_pop: id)}

      x = find_report(p) ->
        {:halt, assign(s, card_pop: id, card_extra: x)}

      x = ClaimLookup.item(id, p["t"] || a[:tid]) ->
        {:halt, assign(s, card_pop: x.id, card_extra: extra(x, a[:card_extra]))}

      true ->
        {:halt, s}
    end
  end

  # ↑/↓ in the popup: the claim's next newer or older version, opened in place (the chat's "here" stays)
  defp version_step(s, k) do
    a = s.assigns
    it = Enum.find(seq(a[:cards], a[:card_extra]), &(&1.id == a.card_pop))

    with %{cl: %{versions: [_, _ | _] = vs} = cl} <- it,
         %{id: id} when is_binary(id) <- Enum.find(vs, &(&1.v == (cl[:posted] || cl.v) + k)) do
      open(id, %{"vp" => "1"}, s)
    else
      _ -> {:halt, s}
    end
  end

  # Lili picks one version of a claim in its popup's Revisions
  defp pick(rid, v, s) do
    a = s.assigns
    it = Enum.find(seq(a[:cards], a[:card_extra]), &(&1.id == rid))

    with {v, ""} <- Integer.parse(to_string(v)),
         %{cl: cl} <- it,
         opts = if(a[:tid], do: [topic: a[:tid]], else: [node: it[:node]]),
         {:ok, _} <- PoliankaWeb.HomeLive.Pages.action(:pick_version, [rid, v, opts]) do
      {:halt, assign(s, card_extra: extra(%{it | cl: Map.put(cl, :picked, v)}, a[:card_extra]))}
    else
      _ -> {:halt, s}
    end
  end

  # a claim found outside the page's list joins the popup's sequence (newest 20 kept)
  defp extra(x, old), do: Enum.take([x | Enum.reject(List.wrap(old), &(&1.id == x.id))], 20)

  # a report shown as a transcript entry: re-read the session's reports and match id
  # The transcript copy of a report can differ from the stored event in its time format or title, so
  # an exact id miss falls back to the session's report nearest in time (within 10 min), shown
  # under the clicked id.
  defp find_report(%{"id" => "rep-" <> _ = id, "s" => sid} = p) when is_binary(sid) and sid != "" do
    case PoliankaWeb.Components.Data.read(:reported, [sid]) do
      {:ok, l} when is_list(l) and l != [] ->
        items = Enum.map(l, &PoliankaWeb.ReportCard.item/1)

        Enum.find(items, &(&1.id == id)) ||
          with t when is_integer(t) <- ms(p["at"]),
               {d, it} <- items |> Enum.map(&{dist(ms(&1.at), t), &1}) |> Enum.min_by(&elem(&1, 0), fn -> nil end),
               true <- d <= 600_000 do
            %{it | id: id}
          else
            _ -> nil
          end

      _ ->
        nil
    end
  end

  defp find_report(_), do: nil

  defp dist(nil, _), do: :infinity
  defp dist(a, b), do: abs(a - b)

  @doc false
  def ms(n) when is_integer(n), do: if(n < 100_000_000_000, do: n * 1000, else: n)
  def ms(n) when is_float(n), do: ms(trunc(n))

  def ms(s) when is_binary(s) and s != "" do
    case Integer.parse(s) do
      {n, ""} ->
        ms(n)

      _ ->
        case DateTime.from_iso8601(s) do
          {:ok, d, _} -> DateTime.to_unix(d, :millisecond)
          _ -> nil
        end
    end
  end

  def ms(_), do: nil

  defp step(s, k) do
    seq = seq(s.assigns[:cards], s.assigns[:card_extra])

    case Enum.find_index(seq, &(&1.id == s.assigns.card_pop)) do
      nil -> s
      i -> assign(s, card_pop: Enum.at(seq, max(0, min(i + k, length(seq) - 1))).id)
    end
  end

  attr :cards, :list, default: []
  attr :pop, :string, default: nil
  attr :extra, :any, default: nil
  attr :here, :string, default: nil, doc: "the chat card the popup was opened from (its claim version reads \"here\")"

  def popup(assigns) do
    seq = if assigns.pop, do: seq(assigns.cards, assigns.extra), else: []
    i = Enum.find_index(seq, &(&1.id == assigns.pop))
    assigns = assign(assigns, i: i, it: i && Enum.at(seq, i), n: length(seq))

    ~H"""
    <dialog id="rp-pop" class={["plk-pop", @n <= 1 && "single"]} phx-hook="RpPop" phx-mounted={JS.ignore_attributes(["open"])} data-open={@it && @it.id} aria-label={(@it && @it.takeaway) || "Full card"}>
    <div class="p-wrap"><div :if={@it} class="p-box"><div class="p-bar"><button type="button" class="p-nav p-prev" phx-click="popnav" phx-value-d="-1" disabled={@i == 0} aria-label="Previous card" title="Previous (←)">‹</button><button type="button" class="p-nav p-next" phx-click="popnav" phx-value-d="1" disabled={@i >= @n - 1} aria-label="Next card" title="Next (→)">›</button><span class="p-ct" aria-live="polite">{if @n > 1, do: "#{@i + 1} / #{@n}"}</span><button type="button" class="p-x" phx-click="popclose" aria-label="Close" title="Close (Esc)">✕</button></div>
    <div class="p-body" tabindex="-1"><C.popcard it={@it} here={@here} /></div></div></div>
    </dialog>
    """
  end
end
