defmodule PoliankaWeb.CardPop do
  @moduledoc """
  The report page's full-card popup on chat pages (manager chat, session transcripts): a click on an
  inline result, milestone or report card opens it, ←/→ pages through the page's cards, Esc closes.

  Glue in a LiveView: `on_mount PoliankaWeb.CardPop` and `<PoliankaWeb.CardPop.popup cards={@cards} pop={@card_pop} extra={@card_extra} />`.
  The sequence is the page's inline cards (`Timeline.cards`: `:item` and `:report`) in time order.
  A report that is a transcript entry (manager chat `polianka.report`) is found by its session and
  time (`phx-value-s`, `phx-value-at`) and shown on its own.
  """
  use Phoenix.Component
  import Phoenix.LiveView
  alias Phoenix.LiveView.JS
  alias PoliankaWeb.ReportLive.Components, as: C

  def on_mount(:default, _params, _session, socket) do
    {:cont, socket |> assign(card_pop: nil, card_extra: nil) |> attach_hook(:card_pop, :handle_event, &event/3)}
  end

  @doc "Feed items of the page's inline cards, oldest first."
  def seq(cards, extra \\ nil) do
    items =
      for c <- List.wrap(cards), it = item(c), it != nil, do: it

    (items ++ List.wrap(extra)) |> Enum.uniq_by(& &1.id) |> Enum.sort_by(&{&1.at, &1.id})
  end

  defp item(%{_card: :item, row: it}) when is_map(it), do: it
  defp item(%{_card: :report, row: r}) when is_map(r), do: PoliankaWeb.ReportCard.item(r)
  defp item(_), do: nil

  @doc false
  def event("pop", %{"id" => id} = p, s) do
    a = s.assigns

    cond do
      Enum.any?(seq(a[:cards], a[:card_extra]), &(&1.id == id)) -> {:halt, assign(s, card_pop: id)}
      x = find_report(p) -> {:halt, assign(s, card_pop: id, card_extra: x)}
      true -> {:halt, s}
    end
  end

  def event("popclose", _, s), do: {:halt, assign(s, card_pop: nil)}
  def event("popnav", %{"d" => d}, s), do: {:halt, step(s, if(d in ["-1", -1], do: -1, else: 1))}

  def event("popkey", %{"key" => k}, s) do
    cond do
      s.assigns[:card_pop] == nil -> {:halt, s}
      k in ["ArrowRight", "j"] -> {:halt, step(s, 1)}
      k in ["ArrowLeft", "k"] -> {:halt, step(s, -1)}
      k == "Escape" -> {:halt, assign(s, card_pop: nil)}
      true -> {:halt, s}
    end
  end

  def event(_, _, s), do: {:cont, s}

  # a report shown as a transcript entry: re-read the session's reports and match id
  defp find_report(%{"id" => "rep-" <> _ = id, "s" => sid, "at" => _}) when is_binary(sid) and sid != "" do
    case PoliankaWeb.Components.Data.read(:reported, [sid]) do
      l when is_list(l) -> l |> Enum.map(&PoliankaWeb.ReportCard.item/1) |> Enum.find(&(&1.id == id))
      _ -> nil
    end
  end

  defp find_report(_), do: nil

  defp step(s, k) do
    seq = seq(s.assigns[:cards], s.assigns[:card_extra])

    case Enum.find_index(seq, &(&1.id == s.assigns.card_pop)) do
      nil -> s
      i -> assign(s, card_pop: Enum.at(seq, max(0, min(i + k, length(seq) - 1))).id)
    end
  end

  attr :cards, :list, default: []
  attr :pop, :string, default: nil
  attr :extra, :map, default: nil

  def popup(assigns) do
    seq = if assigns.pop, do: seq(assigns.cards, assigns.extra), else: []
    i = Enum.find_index(seq, &(&1.id == assigns.pop))
    assigns = assign(assigns, i: i, it: i && Enum.at(seq, i), n: length(seq))

    ~H"""
    <dialog id="rp-pop" class={["plk-pop", @n <= 1 && "single"]} phx-hook="RpPop" phx-mounted={JS.ignore_attributes(["open"])} data-open={@it && @it.id} aria-label={(@it && @it.takeaway) || "Full card"}>
    <div class="p-wrap"><div :if={@it} class="p-box"><div class="p-bar"><button type="button" class="p-nav p-prev" phx-click="popnav" phx-value-d="-1" disabled={@i == 0} aria-label="Previous card" title="Previous (←)">‹</button><button type="button" class="p-nav p-next" phx-click="popnav" phx-value-d="1" disabled={@i >= @n - 1} aria-label="Next card" title="Next (→)">›</button><span class="p-ct" aria-live="polite">{if @n > 1, do: "#{@i + 1} / #{@n}"}</span><button type="button" class="p-x" phx-click="popclose" aria-label="Close" title="Close (Esc)">✕</button></div>
    <div class="p-body" tabindex="-1"><C.popcard it={@it} /></div></div></div>
    </dialog>
    """
  end
end
