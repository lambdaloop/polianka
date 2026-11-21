defmodule PoliankaWeb.Controls.AdoptCard do
  @moduledoc """
  Build-suggestion card with Adopt (port of `_bs9_suggestion.html`).

  Mount: `<.live_component module={PoliankaWeb.Controls.AdoptCard} id={"sg-" <> sg.id} sg={sg} />`

  Assigns:
    * `:id`      (required) use `"sg-" <> sg.id`
    * `:sg`      (required) proposal map: `id, kind ("build_suggestion" | "graduate"), state ("open"…), outcome,
                 node, node_name, created_at, target, body` where body has `title, what, why, mode, evidence,
                 path, worktree, base_commit, patch_path, patch (string), graduated_from`
    * `:actions` (optional) Actions module, default `PoliankaWeb.Actions`
    * `:notify`  (optional) pid; gets `{:control_done, :adopt, sg_id}`

  Adopt calls `Actions.adopt(sg_id)`; the card then shows "adopted (sent)" until the parent re-renders it
  with the resolved state. Reject/Defer are not in the Actions interface yet and are not rendered.
  `what`/`why` render as plain text (no markdown here; the parent may pass pre-rendered safe HTML).
  """
  use Phoenix.LiveComponent
  import PoliankaWeb.Controls.Helpers

  @impl true
  def mount(socket), do: {:ok, assign(socket, sent: false, error: nil, notify: nil)}

  @impl true
  def update(assigns, socket), do: {:ok, assign(socket, assigns)}

  @impl true
  def handle_event("adopt", _p, %{assigns: %{sent: true}} = socket), do: {:noreply, socket}

  def handle_event("adopt", _p, socket) do
    a = socket.assigns
    sid = get(a.sg, :id)
    mod = actions_mod(a)

    case safe(fn -> mod.adopt(sid) end) do
      {:ok, _} ->
        if is_pid(a.notify), do: send(a.notify, {:control_done, :adopt, sid})
        {:noreply, assign(socket, sent: true, error: nil)}

      {:error, r} ->
        {:noreply, assign(socket, error: err_text(r))}
    end
  end

  defp ev_link(e) when is_map(e), do: ev_link(to_string(get(e, :result) || get(e, :ref) || get(e, :id) || inspect(e)))
  defp ev_link("r_" <> _ = e), do: {"/r/#{e}", e}
  defp ev_link("L-" <> _ = e), do: {"/ledger/#{e}", e}
  defp ev_link("P-" <> _ = e), do: {"/ledger/#{e}", e}
  defp ev_link(e), do: {nil, to_string(e)}

  @impl true
  def render(assigns) do
    sg = assigns.sg
    b = get(sg, :body, %{})
    patch = get(b, :patch)

    assigns =
      assign(assigns,
        b: b, sid: get(sg, :id), node: get(sg, :node),
        open: get(sg, :kind) == "build_suggestion" and get(sg, :state) == "open",
        evidence: b |> get(:evidence, []) |> List.wrap() |> Enum.map(&ev_link/1),
        patch: if(is_binary(patch) and patch != "", do: patch),
        base: case get(b, :base_commit) do nil -> nil; c -> String.slice(to_string(c), 0, 8) end
      )

    ~H"""
    <div class="card suggestion" id={@id}>
      <div class="small muted">
        <span :if={@node}><a href={"/n/#{@node}"}>{get(@sg, :node_name) || @node}</a> · </span>{get(@sg, :created_at)} · build suggestion<span :if={get(@b, :mode)}> · {get(@b, :mode)}</span>
        <span :if={get(@b, :graduated_from)} class="chip">graduated from {get(@b, :graduated_from)}</span>
        <span class="chip">{if @sent, do: "adopted (sent)", else: get(@sg, :outcome) || get(@sg, :state)}</span>
      </div>
      <div class="take">{get(@b, :title) || get(@sg, :takeaway) || @sid}</div>
      <div :if={get(@sg, :kind) == "graduate"} class="small muted">Retired: graduation is now a build suggestion (read-only).</div>
      <div :if={get(@b, :what)} class="md"><strong>What.</strong> {get(@b, :what)}</div>
      <div :if={get(@b, :why)} class="md"><strong>Why.</strong> {get(@b, :why)}</div>
      <div :if={@evidence != []} class="small">evidence:
        <%= for {href, e} <- @evidence do %><a :if={href} href={href}>{e}</a><code :if={!href}>{e}</code> <% end %>
      </div>
      <div class="small"><code :if={get(@b, :path)}>{get(@b, :path)}</code><span :if={get(@b, :worktree)}> · worktree <code>{get(@b, :worktree)}</code></span><span :if={@base}> · base <code>{@base}</code></span><span :if={get(@b, :patch_path)}> · patch <code>{get(@b, :patch_path)}</code></span><span :if={get(@sg, :target)}> · → <code>{get(@sg, :target)}</code></span></div>
      <details :if={@patch} open><summary class="small">patch ▸</summary><pre class="diff">{@patch}</pre></details>
      <div :if={@open} class="row">
        <button class="btn primary" phx-click="adopt" phx-target={@myself} disabled={@sent} phx-disable-with="Adopting…">Adopt</button>
        <a :if={@node} class="btn" href={"/n/#{@node}/doc/suggestion?ref=#{@sid}" <> if(get(@b, :path), do: "&path=" <> URI.encode_www_form(get(@b, :path)), else: "")}>Edit</a>
      </div>
      <div :if={@error} class="warn">{@error}</div>
    </div>
    """
  end
end
