defmodule PoliankaWeb.InboxLive do
  @moduledoc """
  /inbox : open inbox items across topics (port of TS inbox.html/_inbox_item.html). Snooze (1 h / until tomorrow),
  Dismiss (not for open asks), Continue for a stopped turn. Dismissed/snoozed state is Lili's (InboxLive.Human).
  Asks are answered on their session page.
  """
  use Phoenix.LiveView
  import PoliankaWeb.HomeLive.Pages, only: [g: 2, ago: 1]
  alias PoliankaWeb.HomeLive.Pages
  alias PoliankaWeb.InboxLive.Human

  @kind %{"ask" => "Question", "turn_error" => "Error", "result" => "Result to review", "ledger" => "Note",
          "proposal" => "Suggestion", "watch" => "Job", "dialog" => "Question", "guard" => "Check", "report" => "Blocked"}
  @rank %{"now" => 3, "soon" => 2, "fyi" => 1}

  @impl true
  def mount(params, session, socket) do
    only = Pages.param(params, session, "topic")
    {:ok, socket |> assign(only: blank(only), load_error: nil, flash_msg: nil, page_title: "Questions") |> load()}
  end

  defp blank(v) when v in [nil, ""], do: nil
  defp blank(v), do: v

  defp load(socket) do
    case Pages.read(:topics, []) do
      {:ok, ts} ->
        ts = Enum.reject(ts, &(g(&1, :archived) in [true, 1]))
        ts = if t = socket.assigns.only, do: Enum.filter(ts, &(g(&1, :id) == t)), else: ts
        if connected?(socket), do: for(t <- ts, do: Pages.subscribe("topic:" <> g(t, :id)))
        names = Map.new(ts, &{g(&1, :id), g(&1, :title) || g(&1, :slug) || g(&1, :id)})
        human = Human.all()

        items =
          ts
          |> Enum.flat_map(fn t ->
            case Pages.read(:table, [g(t, :id), "inbox_items"]) do
              {:ok, rows} -> Enum.map(rows, &Map.put_new(&1, "topic", g(t, :id)))
              _ -> []
            end
          end)
          |> visible(human)
          |> Enum.map(&Map.put(&1, "topic_name", names[&1["topic"]] || &1["topic"]))

        assign(socket, items: items)

      {:error, why} ->
        assign(socket, items: [], load_error: Pages.format_err(why))
    end
  end

  @doc "Open items Lili hasn't dismissed or snoozed, most urgent first."
  def visible(rows, human, now \\ System.os_time(:second)) do
    rows
    |> Enum.filter(&(&1["state"] == "open" and not Human.hidden?(human, &1["id"], now)))
    |> Enum.sort_by(&{-Map.get(@rank, &1["floor_priority"] || &1["priority"], 0), -(&1["score"] || 0), &1["created_at"] || ""})
  end

  @doc "An assumption made for a decided-while-away (or timed-out) ask: ✓ keeps it as Lili's answer."
  def assumption?(it), do: it["source_type"] == "ledger" and it["subkind"] == "ledger:assumption" and is_binary(it["source_id"])

  def kind(%{"subkind" => "ledger:assumption"}), do: "Assumed"
  def kind(it), do: Map.get(@kind, it["source_type"], String.replace(to_string(it["source_type"]), "_", " "))

  @impl true
  def handle_event(ev, %{"iid" => iid, "tid" => tid} = p, socket) when ev in ~w(dismiss snooze continue) do
    {fun, args, ok} =
      case ev do
        "dismiss" -> {:dismiss_inbox, [iid, [topic: tid]], "Dismissed."}
        "snooze" -> {:snooze_inbox, [iid, [topic: tid, hours: hours(p["hours"])]], "Snoozed."}
        "continue" -> {:continue_inbox, [iid, [topic: tid, idem: Pages.idem()]], "Sent: resume."}
      end

    msg =
      case Pages.action(fun, args) do
        {:ok, _} -> ok
        {:error, {_, why}} when is_binary(why) -> "Failed: " <> why
        {:error, why} -> "Failed: " <> Pages.format_err(why)
      end

    {:noreply, socket |> assign(:flash_msg, msg) |> load()}
  end

  def handle_event("keep", %{"lid" => lid, "tid" => tid}, socket) do
    msg =
      case Pages.action(:keep_assumption, [lid, [topic: tid]]) do
        {:ok, _} -> "Kept."
        {:error, {_, why}} when is_binary(why) -> "Failed: " <> why
        {:error, why} -> "Failed: " <> Pages.format_err(why)
      end

    {:noreply, socket |> assign(:flash_msg, msg) |> load()}
  end

  defp hours(h) do
    case Float.parse(to_string(h || "1")) do
      {n, _} when n > 0 -> n
      _ -> 1
    end
  end

  @impl true
  def handle_info({:events, _}, socket), do: {:noreply, load(socket)}
  def handle_info(_, socket), do: {:noreply, socket}

  @impl true
  def render(assigns) do
    ~H"""
    <PoliankaWeb.Layouts.app side={assigns[:side]} cur_topic={assigns[:cur_topic] || @only}>
    <div id="inbox" class="narrow">
      <div class="page-head"><div><h1>All questions</h1>
        <div class="sub">Answer questions and review what your sessions need. Answers go straight back to the waiting session.</div></div></div>
      <p :if={@load_error} class="banner small" id="load-error">{@load_error}</p>
      <p :if={@flash_msg} class="small" id="flash-msg">{@flash_msg}</p>
      <div :for={it <- @items} class="inbox-item" id={"ii-#{it["id"]}"}>
        <div class={"card #{it["floor_priority"] || it["priority"]}"}>
          <div class="meta">
            <span class={["level", (it["floor_priority"] || it["priority"]) == "now" && "now"]}>{kind(it)}</span>
            <a href={"/t/#{it["topic"]}"}>{it["topic_name"]}</a>
            <span :if={it["node"]}>› <a href={"/n/#{it["node"]}"}>session</a></span>
            <span class="sep"></span><span>{ago(it["created_at"])}</span>
          </div>
          <div class="take">{it["takeaway"]}</div>
          <div class="btn-row">
            <a :if={it["source_type"] in ["ask", "dialog"] and it["node"]} class="btn primary" href={"/n/#{it["node"]}"}>Answer</a>
            <button :if={assumption?(it)} class="btn primary" phx-click="keep" phx-value-iid={it["id"]} phx-value-lid={it["source_id"]}
              phx-value-tid={it["topic"]} id={"keep-#{it["id"]}"} title="That's fine: keep it as my answer">✓ Fine</button>
            <a :if={it["source_type"] == "result" and it["source_id"]} class="btn primary" href={"/t/#{it["topic"]}/results"}>Review</a>
            <button :if={it["source_type"] == "turn_error" and it["node"]} class="btn primary" phx-click="continue"
              phx-value-iid={it["id"]} phx-value-tid={it["topic"]} id={"continue-#{it["id"]}"}>Continue</button>
            <button class="btn" phx-click="snooze" phx-value-iid={it["id"]} phx-value-tid={it["topic"]} phx-value-hours="1"
              id={"snooze-#{it["id"]}"}>Snooze 1h</button>
            <button class="btn" phx-click="snooze" phx-value-iid={it["id"]} phx-value-tid={it["topic"]} phx-value-hours="16">Tomorrow</button>
            <button :if={it["source_type"] != "ask"} class="btn" phx-click="dismiss" phx-value-iid={it["id"]}
              phx-value-tid={it["topic"]} id={"dismiss-#{it["id"]}"}>Dismiss</button>
          </div>
        </div>
      </div>
      <p :if={@items == []} class="empty muted">Nothing needs you.</p>
    </div>
    </PoliankaWeb.Layouts.app>
    """
  end
end
