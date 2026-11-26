defmodule PoliankaWeb.PagesB.DocLive do
  @moduledoc "/n/:nid/doc/:doc : view and edit a session document (parity row 23, TS doc sheet)."
  use Phoenix.LiveView
  on_mount {PoliankaWeb.LiveDefaults, [:side, :cur_topic]}
  alias PoliankaWeb.Actions.PagesB

  # live_isolated (tests) has no router params: take them from session["params"]
  defp ps(p, s), do: if(is_map(p), do: p, else: s["params"] || %{})

  @impl true
  def mount(params, session, socket) do
    p = ps(params, session)
    {nid, doc} = {p["nid"], p["doc"]}
    q = Map.take(p, ~w(ref path))
    s = assign(socket, nid: nid, doc: doc, q: q, editing: false, flash_msg: nil, page_title: PagesB.label(doc))
    {:ok, load(s)}
  end

  defp load(s) do
    case PagesB.doc_get(s.assigns.nid, s.assigns.doc, s.assigns.q) do
      {:ok, d} -> assign(s, d: d, load_error: nil)
      {:error, e} -> assign(s, d: nil, load_error: "#{e["error"]}: #{e["detail"]}")
    end
  end

  @impl true
  def handle_event("edit", _, s), do: {:noreply, assign(s, editing: true)}
  def handle_event("cancel", _, s), do: {:noreply, assign(s, editing: false)}

  def handle_event("save", %{"text" => t}, s) do
    case PagesB.doc_put(s.assigns.nid, s.assigns.doc, t, s.assigns.d["base_hash"], s.assigns.q) do
      {:ok, _} ->
        {:noreply, s |> assign(editing: false, flash_msg: "Saved.") |> load()}

      {:error, %{"error" => "conflict"}} ->
        {:noreply, assign(s, flash_msg: "The file changed on the workstation; reload before saving.")}

      {:error, e} ->
        {:noreply, assign(s, flash_msg: "Save failed: #{e["error"]} #{e["detail"]}")}
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <PoliankaWeb.Layouts.app side={@side}>
    <div id="doc" class="pb">
      <div class="page-head"><div><h1>{PagesB.label(@doc)}</h1><div class="sub ell"><a href={"/n/#{@nid}"}>session</a> · {@d && @d["path"]}</div></div>
        <button :if={@d && !@editing} class="btn" phx-click="edit" id="edit">Edit</button></div>
      <p :if={@load_error} class="banner small" id="load-error">{@load_error}</p>
      <p :if={@flash_msg} class="small" id="flash-msg">{@flash_msg}</p>
      <div :if={@d && !@editing} class="card md" id="doc-body">{PoliankaWeb.SessionLive.Md.html(@d["text"] || "")}</div>
      <form :if={@d && @editing} phx-submit="save" id="doc-form">
        <textarea name="text" class="pb-edit" rows="24">{@d["text"]}</textarea>
        <div><button class="btn primary" type="submit">Save</button> <button class="btn ghost" type="button" phx-click="cancel">Cancel</button></div>
      </form>
    </div>
    </PoliankaWeb.Layouts.app>
    """
  end
end
