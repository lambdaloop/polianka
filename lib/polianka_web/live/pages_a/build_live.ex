defmodule PoliankaWeb.PagesA.BuildLive do
  @moduledoc """
  /t/:tid/build: spec/fix gates, worktrees, build suggestions and commit revert (port of bs9_build.html and its
  `_bs9_*` partials, row 17).
  """
  use Phoenix.LiveView
  on_mount {PoliankaWeb.LiveDefaults, [:side, :cur_topic]}
  import PoliankaWeb.HomeLive.Pages, only: [ago: 1]
  alias PoliankaWeb.PagesA.Common
  alias PoliankaWeb.Read.PagesA, as: R

  @impl true
  def mount(params, session, socket), do: {:ok, Common.mount(params, session, socket, "Changes", :build)}

  @impl true
  def handle_info({:events, _}, socket), do: {:noreply, Common.load(socket)}
  def handle_info(_, socket), do: {:noreply, socket}

  @impl true
  def handle_event("revert", %{"sha" => sha}, socket) do
    tid = socket.assigns.tid

    {:noreply,
     Common.act(socket, "Revert of #{R.short(sha)} sent.", fn ->
       Common.actions().revert_commit(tid, sha, idem_key: "revert-#{sha}")
     end)}
  end

  @empty %{
    gates: [],
    open_gates: [],
    closed_gates: [],
    worktrees: [],
    removed_worktrees: [],
    suggestions: [],
    resolved_suggestions: []
  }

  @impl true
  def render(assigns) do
    assigns = assign(assigns, :d, assigns[:data] || @empty)

    ~H"""
    <PoliankaWeb.Layouts.app side={@side} cur_topic={@cur_topic || @tid}>
    <div class="topic-page pa-page" id="build-page">
      <div class="page-head"><h1>Changes</h1><div class="sub"><a href={"/t/#{@tid}/overview"}>topic</a> · gates, worktrees, suggestions · root-made commits can be reverted here or from the <a href={"/t/#{@tid}/audit"}>activity log</a></div></div>
      <p :if={@load_error} class="banner small" id="load-error">{@load_error}</p>
      <p :if={@flash_msg} class="banner small" id="pa-msg">{@flash_msg}</p>

      <h3>Open gates</h3>
      <p :if={@d.open_gates == []} class="small muted">No open gates.</p>
      <div id="open-gates"><.gate :for={g <- @d.open_gates} g={g} /></div>

      <h3>Worktrees</h3>
      <.worktrees rows={@d.worktrees} id="worktrees" />

      <h3>Build suggestions</h3>
      <p :if={@d.suggestions == []} class="small muted">No open build suggestions.</p>
      <div id="suggestions"><.suggestion :for={s <- @d.suggestions} s={s} /></div>

      <div :if={@d.closed_gates != []} id="closed-gates"><h3>Other gates</h3><.gate :for={g <- @d.closed_gates} g={g} /></div>
      <div :if={@d.resolved_suggestions != []} id="resolved-suggestions"><h3>Resolved suggestions</h3><.suggestion :for={s <- @d.resolved_suggestions} s={s} /></div>
      <details :if={@d.removed_worktrees != []}><summary>removed worktrees ({length(@d.removed_worktrees)})</summary><.worktrees rows={@d.removed_worktrees} id="removed-worktrees" /></details>
    </div>
    </PoliankaWeb.Layouts.app>
    """
  end

  attr :g, :map, required: true

  defp gate(assigns) do
    ~H"""
    <div class="card gate pa-row" id={"gate-#{@g["node"]}-#{@g["gate_type"]}-#{@g["ref"]}"}>
      <div class="small muted pa-line"><a href={"/n/#{@g["node"]}"}>{@g["node_name"] || @g["node"]}</a> · {ago(@g["updated_at"])} · {if @g["gate_type"] == "spec", do: "spec", else: "fix"} gate</div>
      <div class="pa-take">{@g["gate_type"] || "spec"} {@g["ref"]} <span class={"chip #{state_cls(@g["state"])}"}>{@g["state"]}</span><span :if={@g["last_op"] == "deviation"} class="chip hold">deviation</span></div>
      <div :if={@g["last_op"] == "spec_superseded"} class="banner small">Agent edited the approved spec: needs re-approval.</div>
      <div class="small pa-line"><code :if={@g["spec_path"]}>{@g["spec_path"]}</code><span :if={@g["spec_sha"]}> @ <code>{String.slice(@g["spec_sha"], 0, 12)}</code></span><span :if={@g["diff_sha"]}> diff <code>{String.slice(@g["diff_sha"], 0, 12)}</code></span><span :if={@g["commit"]}> · commit <code>{String.slice(@g["commit"], 0, 12)}</code></span></div>
      <div :if={@g["rebounds"] != []} class="small muted">Your edits kept the approval ({length(@g["rebounds"])}×).</div>
      <button :if={@g["commit"] && @g["state"] in ~w(committed done)} class="btn" phx-click="revert" phx-value-sha={@g["commit"]}
        data-confirm={"Revert commit #{String.slice(@g["commit"], 0, 12)} (git revert on the current branch)?"}>Undo (revert {R.short(@g["commit"])})</button>
    </div>
    """
  end

  attr :rows, :list, required: true
  attr :id, :string, required: true

  defp worktrees(assigns) do
    ~H"""
    <p :if={@rows == []} class="small muted">No worktrees.</p>
    <div :if={@rows != []} class="pa-scroll">
    <table class="tbl pa-tbl" id={@id}>
      <tr><th>Name</th><th>Owner</th><th>Purpose</th><th>Branch</th><th>Base</th><th>State</th><th>Diff</th></tr>
      <tr :for={w <- @rows} id={"wt-#{w["name"]}"}>
        <td><code>{w["name"]}</code></td><td><a :if={w["node"]} href={"/n/#{w["node"]}"}>{w["node_name"] || w["node"]}</a></td>
        <td>{w["purpose"]}</td><td><code>{w["branch"]}</code></td><td><code>{R.short(w["base_commit"])}</code></td>
        <td>{wt_state(w)}<span :if={w["last_commit_sha"]}> · last <code>{R.short(w["last_commit_sha"])}</code></span></td>
        <td>{if w["diff_lines"] != nil, do: "+#{w["diff_lines"]} lines / #{w["diff_files"] || 0} files", else: "-"}</td>
      </tr>
    </table>
    </div>
    """
  end

  attr :s, :map, required: true

  defp suggestion(assigns) do
    assigns = assign(assigns, :b, assigns.s["body"] || %{})

    ~H"""
    <div class="card suggestion pa-row" id={"sg-#{@s["id"]}"}>
      <div class="small muted pa-line"><a :if={@s["node"]} href={"/n/#{@s["node"]}"}>{@s["node_name"] || @s["node"]} · </a>{ago(@s["created_at"])} · build suggestion<span :if={@b["mode"]}> · {@b["mode"]}</span> <span class="chip">{@s["outcome"] || @s["state"]}</span></div>
      <div class="pa-take">{@b["title"] || @s["takeaway"] || @s["id"]}</div>
      <div :if={@s["kind"] == "graduate"} class="small muted">Retired: graduation is now a build suggestion (read-only).</div>
      <div :if={@b["what"]} class="small"><strong>What.</strong> {@b["what"]}</div>
      <div :if={@b["why"]} class="small"><strong>Why.</strong> {@b["why"]}</div>
      <div class="small pa-line"><code :if={@b["path"]}>{@b["path"]}</code><span :if={@b["worktree"]}> · worktree <code>{@b["worktree"]}</code></span><span :if={@b["base_commit"]}> · base <code>{R.short(@b["base_commit"])}</code></span><span :if={@s["target"]}> · → <code>{@s["target"]}</code></span></div>
      <details :if={is_binary(@b["patch"]) and @b["patch"] != ""}><summary class="small">patch</summary><pre class="diff pa-diff"><span :for={l <- diff_lines(@b["patch"])} class={l.cls}>{l.text <> "\n"}</span></pre></details>
    </div>
    """
  end

  @doc "Unified diff → [{cls, text}] (bs9_build.diff_html), capped at 3000 lines."
  def diff_lines(text) do
    lines = String.split(text || "", "\n")
    shown = lines |> Enum.take(3000) |> Enum.map(&%{cls: diff_cls(&1), text: &1})
    if length(lines) > 3000, do: shown ++ [%{cls: "muted", text: "… #{length(lines) - 3000} more lines"}], else: shown
  end

  defp diff_cls("+++" <> _), do: ""
  defp diff_cls("---" <> _), do: ""
  defp diff_cls("+" <> _), do: "add"
  defp diff_cls("-" <> _), do: "del"
  defp diff_cls("@@" <> _), do: "hunk"
  defp diff_cls(_), do: ""

  defp state_cls(s) when s in ~w(approved committed done), do: "st-ok"
  defp state_cls(s) when s in ~w(submitted rejected), do: "hold"
  defp state_cls(_), do: ""

  defp wt_state(%{"state" => "removed"}), do: "removed"
  defp wt_state(%{"dirty" => d}) when d in [1, true], do: "dirty"
  defp wt_state(_), do: "clean"
end
