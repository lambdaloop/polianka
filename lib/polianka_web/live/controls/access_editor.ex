defmodule PoliankaWeb.Controls.AccessEditor do
  @moduledoc """
  D51 access editor (TS access-card "Edit" option and the session access sheet).

  Mount, answering an access ask with `option: "edit"`:
      <.live_component module={PoliankaWeb.Controls.AccessEditor} id={"acc-" <> ask["id"]} ask={ask} />
  or changing a session's access directly (`Actions.set_access/3`):
      <.live_component module={PoliankaWeb.Controls.AccessEditor} id="acc" node={session} />

  Assigns: `:ask` (ask row; its proposed access is read from `fields.access` / `access`) or `:node` (session row
  with `access`), optional `:actions`, `:notify` (pid → `{:control_done, :answer_ask | :set_access, id}`).
  A widening of a session's access asks once more (`confirm_needed`) before it is sent with `confirm_widen`.
  """
  use Phoenix.LiveComponent
  import PoliankaWeb.Controls.Helpers
  alias PoliankaWeb.Actions.Access

  @impl true
  def mount(socket), do: {:ok, assign(socket, error: nil, confirm: nil, done: false, notify: nil, ask: nil, node: nil, open: false)}

  @impl true
  def update(%{ack_clear: c}, socket), do: {:ok, PoliankaWeb.Ack.clear(socket, c)}

  def update(assigns, socket) do
    socket = assign(socket, assigns)
    a = socket.assigns
    src = if a.ask, do: proposed(a.ask), else: get(a.node || %{}, :access)
    {:ok, assign(socket, acc: Access.normalize(decode(src)))}
  end

  @impl true
  def handle_event("toggle", _p, socket), do: {:noreply, assign(socket, open: not socket.assigns.open, error: nil, confirm: nil)}

  def handle_event("save", p, socket) do
    a = socket.assigns
    acc = from_form(p)
    mod = actions_mod(a)

    {fun, id, res} =
      if a.ask do
        id = get(a.ask, :id)
        {:answer_ask, id, safe(fn -> mod.answer_ask(id, %{"option" => "edit", "access" => acc}) end)}
      else
        id = get(a.node, :id)
        {:set_access, id, safe(fn -> mod.set_access(id, acc, confirm_widen: p["confirm_widen"] == "true") end)}
      end

    case res do
      {:ok, _} ->
        if is_pid(a.notify), do: send(a.notify, {:control_done, fun, id})
        {:noreply, socket |> assign(done: true, open: false, error: nil, confirm: nil, acc: acc) |> PoliankaWeb.Ack.later(:done, false)}

      {:error, {:confirm_needed, msg, _}} ->
        {:noreply, assign(socket, confirm: msg, acc: acc, error: nil)}

      {:error, r} ->
        {:noreply, assign(socket, error: err_text(r), acc: acc)}
    end
  end

  @doc false
  def from_form(p) do
    Access.normalize(%{
      "read" => p["read"] || "**", "write" => p["write"] || "", "data_write" => p["data_write"] || "",
      "job_hosts" => p["job_hosts"] || "", "network" => p["network"] || "off",
      "commit" => p["commit"] == "true", "jobs" => p["jobs"] == "true", "confirm_deletes" => p["confirm_deletes"] == "true",
      "notes" => p["notes"]
    })
  end

  defp proposed(ask) do
    f = decode(get(ask, :fields)) || %{}
    f["access"] || get(ask, :access) || f["proposed"]
  end

  defp decode(v) when is_binary(v), do: (case JSON.decode(v) do {:ok, x} -> x; _ -> nil end)
  defp decode(v), do: v

  defp lines(l), do: Enum.join(l || [], "\n")

  @impl true
  def render(assigns) do
    ~H"""
    <div id={@id} class="acc-ed">
      <button :if={not @open} type="button" class="btn ghost" phx-click="toggle" phx-target={@myself}>
        {if @ask, do: "Edit…", else: "Change access…"}
      </button>
      <span :if={@done} class="small muted">sent</span>
      <form :if={@open} phx-submit="save" phx-target={@myself} class="acc-form">
        <label>Reads<textarea name="read" rows="2">{lines(@acc["read"])}</textarea></label>
        <label>Writes<textarea name="write" rows="2" placeholder="one path or glob per line">{lines(@acc["write"])}</textarea></label>
        <label>Data writes<textarea name="data_write" rows="2">{lines(@acc["data_write"])}</textarea></label>
        <label>Network
          <select name="network">
            <option :for={n <- ~w(off hub-only on)} value={n} selected={@acc["network"] == n}>{n}</option>
          </select>
        </label>
        <label><input type="checkbox" name="commit" value="true" checked={@acc["commit"]}/> Commits</label>
        <label><input type="checkbox" name="jobs" value="true" checked={@acc["jobs"]}/> Jobs</label>
        <label>Job hosts<input name="job_hosts" value={Enum.join(@acc["job_hosts"], ", ")}/></label>
        <label><input type="checkbox" name="confirm_deletes" value="true" checked={@acc["confirm_deletes"]}/> Confirm deletes</label>
        <label>Notes<input name="notes" value={@acc["notes"] || ""}/></label>
        <div :if={@confirm} class="warn">{@confirm}<input type="hidden" name="confirm_widen" value="true"/></div>
        <div :if={@error} class="warn">{@error}</div>
        <div class="cdlg-acts">
          <button type="button" class="btn ghost" phx-click="toggle" phx-target={@myself}>Cancel</button>
          <button class="btn">{cond do
            @confirm -> "Confirm wider access"
            @ask -> "Allow edited"
            true -> "Save"
          end}</button>
        </div>
      </form>
    </div>
    """
  end
end
