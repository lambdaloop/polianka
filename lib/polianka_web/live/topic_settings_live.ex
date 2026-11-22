defmodule PoliankaWeb.TopicSettingsLive do
  @moduledoc "/t/:tid/settings : topic switches, per-topic models, presence, archive (port of hub topic_settings.html)."
  use Phoenix.LiveView
  alias PoliankaWeb.HomeLive.Pages
  alias PoliankaWeb.SessionModels

  @switches [{"auto_approve_starts", "Auto-approve session starts"}, {"auto_relaunch", "Relaunch crashed sessions automatically"},
             {"llm_ranking", "Rank the ledger with the LLM"}]

  @impl true
  def mount(params, session, socket) do
    tid = Pages.param(params, session, "tid")
    if connected?(socket), do: Pages.subscribe("topic:" <> tid)
    {:ok, socket |> assign(tid: tid, flash_msg: nil, page_title: "Topic settings") |> load()}
  end

  defp load(s) do
    s = Pages.assign_read(s, :row, :topic_settings_row, [s.assigns.tid], nil)
    assign(s, models: SessionModels.get(s.assigns.tid), global: SessionModels.get(nil))
  end

  defp settings(nil), do: %{}
  defp settings(r) do
    case r["settings"] do
      %{} = m -> m
      b when is_binary(b) -> (case JSON.decode(b) do {:ok, %{} = m} -> m; _ -> %{} end)
      _ -> %{}
    end
  end

  defp say(s, r, ok), do: s |> assign(:flash_msg, case r do {:ok, _} -> ok; :ok -> ok; {:error, m} -> Pages.format_err(m) end) |> load()

  @impl true
  def handle_event("toggle", %{"key" => k}, s) do
    on = settings(s.assigns.row)[k] == true
    {:noreply, say(s, Pages.action(:topic_settings, [s.assigns.tid, %{k => not on}, [idem: Pages.idem()]]), "Saved.")}
  end

  def handle_event("models", params, s) do
    r = with {:ok, m} <- SessionModels.parse_form(params), do: SessionModels.put(s.assigns.tid, m)
    {:noreply, say(s, r, "Models for this topic saved.")}
  end

  def handle_event("presence", %{"state" => st}, s),
    do: {:noreply, say(s, Pages.action(:set_presence, [s.assigns.tid, st, [idem: Pages.idem()]]), "Presence: #{st}.")}

  def handle_event("archive", _, s), do: {:noreply, say(s, Pages.action(:archive_topic, [s.assigns.tid, []]), "Archived.")}
  def handle_event("unarchive", _, s), do: {:noreply, say(s, Pages.action(:unarchive_topic, [s.assigns.tid, []]), "Restored.")}

  @impl true
  def handle_info({:events, _}, s), do: {:noreply, load(s)}
  def handle_info(_, s), do: {:noreply, s}

  @impl true
  def render(assigns) do
    assigns = assign(assigns, set: settings(assigns.row), switches: @switches)

    ~H"""
    <PoliankaWeb.Layouts.app side={assigns[:side]} cur_topic={assigns[:cur_topic] || @tid}>
    <div id="topic-settings">
      <div class="page-head"><div><h1>Settings · {@row && (@row["title"] || @row["name"])}</h1>
        <div class="sub">How this topic runs.</div></div></div>
      <p :if={assigns[:load_error]} class="banner small" id="load-error">{assigns[:load_error]}</p>
      <p :if={@flash_msg} class="small" id="flash-msg">{@flash_msg}</p>

      <section class="card" id="switches">
        <div :for={{k, label} <- @switches} class="small">
          <button class="btn" phx-click="toggle" phx-value-key={k} id={"sw-#{k}"}>{if @set[k] == true, do: "On", else: "Off"}</button> {label}
        </div>
      </section>

      <section class="card" id="presence"><h2>Presence</h2>
        <p class="small">Now: <strong>{(@row && @row["presence"]) || "auto"}</strong></p>
        <button :for={st <- ~w(present away auto)} class="btn" phx-click="presence" phx-value-state={st} id={"presence-#{st}"}>{st}</button>
      </section>

      <section class="card" id="models"><h2>Models for new sessions here</h2>
        <form phx-submit="models" id="models-form">
          <div :for={m <- SessionModels.modes()} class="small">
            <label>{m}</label>
            <input name={"model_#{m}"} value={get_in(@models, [m, "model"])} placeholder={get_in(@global, [m, "model"]) || "default"}/>
            <select name={"thinking_#{m}"}>
              <option value="">thinking: default</option>
              <option :for={t <- SessionModels.thinking_levels()} value={t} selected={get_in(@models, [m, "thinking"]) == t}>{t}</option>
            </select>
          </div>
          <button class="btn">Save</button>
        </form>
      </section>

      <section class="card" id="archive">
        <button :if={!(@row && @row["archived"] in [1, true])} class="btn" phx-click="archive" data-confirm="Archive this topic?" id="archive-btn">Archive topic</button>
        <button :if={@row && @row["archived"] in [1, true]} class="btn" phx-click="unarchive" id="unarchive-btn">Restore topic</button>
      </section>
    </div>
    </PoliankaWeb.Layouts.app>
    """
  end
end
