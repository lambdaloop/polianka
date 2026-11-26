defmodule PoliankaWeb.Controls.CompleteDialog do
  @moduledoc """
  ✔ Mark complete dialog (port of `_complete_dialog.html` + the dialog bits of `complete.js`).

  Mount: `<.live_component module={PoliankaWeb.Controls.CompleteDialog} id="cmpl" node={@node} />`
  (also mounted by `SessionMenu` for "✔ Mark complete…").

  Assigns:
    * `:id`        (required)
    * `:node`      (required) session row; uses `id`, `name`, `status` ("working" ⇒ asks after-turn / stop-now)
    * `:outcome`   (optional) prefill, e.g. the latest report takeaway
    * `:live_kids` (optional) list of live child session rows (`name`); offers "also complete them" (default on)
    * `:show`      (optional, default true) render the `<dialog>` open (`data-autoshow`)
    * `:on_close`  (optional) `Phoenix.LiveView.JS` run on Cancel / after success (default hides the dialog)
    * `:actions`   (optional) Actions module, default `PoliankaWeb.Actions`
    * `:notify`    (optional) pid; gets `{:control_done, :complete, nid}` after a successful call

  Submit calls `Actions.complete(nid, outcome: str, when: :after_turn | :now, children: :complete | :keep,
  idem_key: key)`. The idem_key is fixed per dialog instance, so a double submit is one command.
  Errors render into `#cmpl-err`.
  """
  use Phoenix.LiveComponent
  import PoliankaWeb.Controls.Helpers
  alias Phoenix.LiveView.JS

  @impl true
  def mount(socket) do
    socket = assign(socket, error: nil, done: false, idem_key: idem_key(), outcome: "")
    {:ok, assign(socket, live_kids: [], show: true, on_close: nil, notify: nil)}
  end

  @impl true
  def update(assigns, socket), do: {:ok, assign(socket, assigns)}

  @impl true
  def handle_event("submit", params, socket) do
    a = socket.assigns
    nid = get(a.node, :id)
    kids = if params["children"] |> List.wrap() |> Enum.member?("complete"), do: :complete, else: :keep
    kids = if a.live_kids == [], do: :keep, else: kids
    whn = if params["when"] == "now", do: :now, else: :after_turn
    outcome = params |> Map.get("outcome", "") |> String.trim() |> String.slice(0, 300)
    mod = actions_mod(a)

    case safe(fn -> mod.complete(nid, outcome: outcome, when: whn, children: kids, idem_key: a.idem_key) end) do
      {:ok, _} ->
        if is_pid(a.notify), do: send(a.notify, {:control_done, :complete, nid})
        {:noreply, assign(socket, done: true, error: nil)}

      {:error, r} ->
        {:noreply, assign(socket, error: err_text(r))}
    end
  end

  @impl true
  def render(assigns) do
    assigns =
      assign(assigns,
        nid: get(assigns.node, :id),
        name: get(assigns.node, :name) || get(assigns.node, :id),
        working: get(assigns.node, :status) in ["working", :working],
        close: assigns.on_close || JS.hide(to: "##{assigns.id}") |> JS.dispatch("plk:dlg-close", to: "##{assigns.id}"),
        nkids: length(assigns.live_kids)
      )

    ~H"""
    <dialog class="cdlg" id={@id} open={@show and not @done} data-autoshow phx-hook="AutoModal" aria-labelledby={"#{@id}-h"}>
      <form class="cdlg-body" phx-submit="submit" phx-target={@myself}>
        <h2 id={"#{@id}-h"}>✔ Mark {@name} complete?</h2>
        <p class="small muted">Its process stops; the chat stays readable. Sending it a message later reopens it.</p>
        <label class="fld"><span>Outcome <span class="muted small">(one line, optional)</span></span>
          <input type="text" name="outcome" maxlength="300" value={@outcome} placeholder="what it found or did" autofocus /></label>
        <fieldset :if={@working} class="fld cmpl-when"><legend>It is working right now</legend>
          <label><input type="radio" name="when" value="after_turn" checked /> After this turn <span class="hint muted small">let it finish what it is doing</span></label>
          <label><input type="radio" name="when" value="now" /> Stop now <span class="hint muted small">abort the current turn</span></label>
        </fieldset>
        <fieldset :if={@nkids > 0} class="fld cmpl-kids"><legend>Its sessions</legend>
          <input type="hidden" name="children[]" value="keep" />
          <label><input type="checkbox" name="children[]" value="complete" checked /> Also complete {@nkids} child session{plural(@nkids)} <span class="hint muted small">{@live_kids |> Enum.take(5) |> Enum.map(&get(&1, :name)) |> Enum.join(", ")}{if @nkids > 5, do: ", …"}</span></label>
        </fieldset>
        <div id={"#{@id}-err"} class="cmpl-err"><div :if={@error} class="warn">{@error}</div></div>
        <div class="cdlg-acts">
          <button type="submit" class="btn primary" phx-disable-with="✔ Marking…">✔ Mark complete</button>
          <button type="button" class="btn ghost" data-dlg-close phx-click={@close}>Cancel</button>
        </div>
      </form>
    </dialog>
    """
  end
end
