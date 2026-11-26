defmodule PoliankaWeb.PagesB.DiffLive do
  @moduledoc "/diff/:sha (unified diff blob) and /diff/:sha?vs=old (word diff of two texts): parity row 30."
  use Phoenix.LiveView
  on_mount {PoliankaWeb.LiveDefaults, [:side, :cur_topic]}
  alias PoliankaWeb.Read.PagesB

  # live_isolated (tests) has no router params: take them from session["params"]
  defp ps(p, s), do: if(is_map(p), do: p, else: s["params"] || %{})

  @impl true
  def mount(params, session, socket) do
    p = ps(params, session)
    sha = p["sha"]
    s = assign(socket, page_title: "Diff", lines: nil, total: 0, wd: nil, load_error: nil)

    {:ok,
     case {PagesB.blob(sha), p["vs"]} do
       {{:ok, new}, vs} when is_binary(vs) and vs != "" ->
         case PagesB.blob(vs) do
           {:ok, old} -> assign(s, wd: PagesB.word_diff(old, new))
           _ -> assign(s, load_error: "Older version not found.")
         end

       {{:ok, t}, _} ->
         {l, n} = PagesB.diff_lines(t)
         assign(s, lines: l, total: n)

       _ ->
         assign(s, load_error: "Diff not found.")
     end}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <PoliankaWeb.Layouts.app side={@side}>
    <div id="diff" class="pb">
      <div class="page-head"><div><h1>Diff</h1></div></div>
      <p :if={@load_error} class="banner small" id="load-error">{@load_error}</p>
      <pre :if={@lines} class="pb-diff" id="udiff"><span :for={{c, l} <- @lines} class={"d-" <> c}>{l}{"\n"}</span></pre>
      <p :if={@lines && @total > length(@lines)} class="small muted" id="cap">Showing {length(@lines)} of {@total} lines.</p>
      <div :if={@wd} id="wdiff">
        <p class="small muted">{if @wd.same, do: "No changes.", else: "+#{@wd.added} / −#{@wd.removed} words"}</p>
        <pre class="pb-diff pb-wd"><span :for={{k, t} <- @wd.ops} class={"w-#{k}"}>{t}</span></pre>
      </div>
    </div>
    </PoliankaWeb.Layouts.app>
    """
  end
end
