defmodule PoliankaWeb.SessionLive.AskComponents do
  @moduledoc """
  Ask cards of the session page: the open ask with its answer buttons / question form
  (`ask_card/1`, port of _ask_card.html) and the muted one-line outcome of a decided ask
  (`ask_outcome/1`). `PoliankaWeb.SessionLive.Components` delegates to these.
  """
  use Phoenix.Component
  import PoliankaWeb.Components.Data, only: [g: 2]

  attr :a, :map, required: true

  attr :tid, :any,
    default: nil,
    doc: "topic of the ask: answers go with it (topic manager page shows other sessions' asks)"

  attr :from, :any, default: nil, doc: "asking session's name, shown on the topic manager's page"

  attr :dom, :string,
    default: "ask",
    doc: "dom id prefix (inline chat copies use \"cask\" so they don't clash with the rail)"

  def ask_card(assigns) do
    assigns = ask_assigns(assigns)

    ~H"""
    <div class={"card ask pcx ask-#{@kind} #{if @status != "open", do: @status}"} id={"#{@dom}-#{@id}"} data-pc={"ask:#{@id}"} data-node={@node}
      data-pop={@pop} tabindex={@pop && "0"} title={@pop && "Open the full card"}>
      <div class="meta pc-head">
        <span class="ask-kicker">{@kicker}</span>
        <span :if={@from} class="ask-from tiny muted">· {@from}</span>
        <span class="pc-take">{@take}</span>
      </div>
      <div class="pc-body">
        <div class="take ask-take">{@take}</div>
        <p :if={@q && @q != @take} class="ask-q">{@q}</p>
        <.ask_qset :if={@status == "open" and @qset != []} dom={@dom} id={@id} node={@node} atid={@atid} qset={@qset} partial={@partial} />
        <div :if={@status == "open" and @qset == []} class="opts row">
          <button :for={o <- @opts} type="button" class="btn" phx-click="answer" phx-value-ask={@id}
            phx-value-answer={opt_id(o)} phx-value-node={@node} phx-value-topic={@atid} title={g(o, :consequence)}>{opt_label(o)}</button>
          <.live_component :if={@edit} module={PoliankaWeb.Controls.AccessEditor} id={"#{@dom}-acc-#{@id}"} ask={@a} />
        </div>
        <div :if={@status == "open" and @gopts != []} class="ask-always" data-ask-always>
          <span class="aa-k">Always allow</span>
          <span class="aa-btns"><button :for={o <- @gopts} type="button" class="btn sm ghost" phx-click="answer" phx-value-ask={@id}
            phx-value-answer={opt_id(o)} phx-value-node={@node} phx-value-topic={@atid} title={g(o, :consequence)}>{opt_label(o)}</button></span>
          <span :if={@allows} class="aa-allows small muted" title="what this allows">{@allows}</span>
        </div>
        <div :if={@status == "open" and @grant_ref} class="small muted">grant {@grant_ref} did not cover this.</div>
        <.ask_free :if={@status == "open" and @qset == []} id={@id} node={@node} atid={@atid} />
      </div>
    </div>
    """
  end

  attr :dom, :string, required: true
  attr :id, :string, required: true
  attr :node, :any, default: nil
  attr :atid, :any, default: nil
  attr :qset, :list, required: true
  attr :partial, :boolean, default: false

  defp ask_qset(assigns) do
    ~H"""
    <form phx-submit="answer" class="ask-qset" id={"#{@dom}-qs-#{@id}"}>
      <input type="hidden" name="ask" value={@id} />
      <input :if={@node} type="hidden" name="node" value={@node} />
      <input :if={@atid} type="hidden" name="topic" value={@atid} />
      <fieldset :for={{qq, i} <- Enum.with_index(@qset)} class="ask-qs-q">
        <legend class="ask-q">{g(qq, :question) || g(qq, :q) || g(qq, :id)}<span :if={@partial and g(qq, :skip) not in [false, 0]} class="tiny muted"> (optional)</span></legend>
        <label :for={o <- qopts(qq)} class="ask-qs-opt" title={g(o, :consequence)}>
          <input :if={g(qq, :multi) in [true, 1]} type="checkbox" name={"answers[#{g(qq, :id) || i}][options][]"} value={opt_id(o)} />
          <input :if={g(qq, :multi) not in [true, 1]} type="radio" name={"answers[#{g(qq, :id) || i}][option]"} value={opt_id(o)} />
          {opt_label(o)}
        </label>
        <input :if={g(qq, :allow_free_text) not in [false, 0]} type="text" name={"answers[#{g(qq, :id) || i}][text]"} placeholder={if qopts(qq) == [], do: "Your answer…", else: "Or in your own words…"} autocomplete="off" />
      </fieldset>
      <button class="btn primary">Answer</button>
    </form>
    """
  end

  attr :id, :string, required: true
  attr :node, :any, default: nil
  attr :atid, :any, default: nil

  defp ask_free(assigns) do
    ~H"""
    <form phx-submit="answer" class="ask-free row">
      <input type="hidden" name="ask" value={@id} />
      <input :if={@node} type="hidden" name="node" value={@node} />
      <input :if={@atid} type="hidden" name="topic" value={@atid} />
      <input type="text" name="answer" placeholder="Answer in your own words…" autocomplete="off" />
      <button class="btn primary">Answer</button>
    </form>
    """
  end

  defp ask_assigns(assigns) do
    a = assigns.a
    qs = json_list(g(a, :questions) || [])

    # a question set of several questions answers through one form (answers[qid][option|options[]|text])
    qset = if length(qs) > 1, do: qs, else: []
    q = g(a, :question) || qs |> List.first() |> then(&(g(&1, :question) || g(&1, :q)))
    opts = json_list(g(a, :options) || qs |> List.first() |> then(&(g(&1, :options) || [])))
    access? = to_string(g(a, :irreversible_class)) == "access"
    {edit?, gopts, opts} = split_opts(opts, access?)

    status = to_string(g(a, :status) || "open")
    kind = PoliankaWeb.Read.Timeline.kind(a)
    node = g(a, :node) || g(a, :session)
    tid = assigns.tid || g(a, :topic)

    assign(assigns,
      id: to_string(g(a, :id)),
      take: g(a, :takeaway),
      q: q,
      qset: qset,
      partial: g(a, :allow_partial) in [true, 1],
      opts: opts,
      gopts: gopts,
      allows: g(g(a, :gate) || %{}, :allows),
      grant_ref: g(a, :grant_ref),
      status: status,
      kind: kind,
      kicker: PoliankaWeb.Read.Timeline.kicker(kind, status == "open"),
      node: node && to_string(node),
      atid: tid && to_string(tid),
      edit: edit?,
      # Start / access-request card: click opens the full popup (PoliankaWeb.StartCardController)
      pop: pop_url(a, access?, node, tid)
    )
  end

  # a list that may arrive as a JSON string (anything undecodable is empty)
  defp json_list(v) when is_binary(v) do
    case JSON.decode(v) do
      {:ok, l} when is_list(l) -> l
      _ -> []
    end
  end

  defp json_list(v), do: v

  # access asks: "edit" opens PoliankaWeb.Controls.AccessEditor (answer_ask option=edit + access)
  # TS _ask_card.html permissions revamp: standing grants (grant_*) go on one compact "Always allow" row
  # under the main (allow once) buttons; access cards keep theirs inline
  defp split_opts(opts, access?) do
    edit? = access? and Enum.any?(opts, &(opt_id(&1) == "edit"))
    opts = if access?, do: Enum.reject(opts, &(opt_id(&1) == "edit")), else: opts

    {gopts, opts} =
      if access?, do: {[], opts}, else: Enum.split_with(opts, &String.starts_with?(to_string(opt_id(&1)), "grant_"))

    {edit?, gopts, opts}
  end

  defp qopts(q) do
    case g(q, :options) do
      l when is_list(l) -> l
      b when is_binary(b) -> json_list(b)
      _ -> []
    end
  end

  # Start / access-request and build-spec cards: a click opens the full card popup (start_card.js [data-pop])
  defp pop_url(a, access?, node, tid) do
    q = "?" <> URI.encode_query(if(node, do: [node: node], else: [topic: tid]))

    cond do
      access? -> "/frag/start/#{g(a, :id)}" <> q
      PoliankaWeb.Components.SpecCard.spec?(stringify(a)) -> "/frag/spec/#{g(a, :id)}" <> q
      true -> nil
    end
  end

  defp stringify(a) when is_map(a), do: Map.new(a, fn {k, v} -> {to_string(k), v} end)

  attr :a, :map, required: true
  attr :from, :any, default: nil
  attr :dom, :string, default: "askd"

  @doc "A decided ask (answered / allowed / denied / started / cancelled) as one muted line."
  def ask_outcome(assigns) do
    {kicker, take, verdict} = PoliankaWeb.Read.Timeline.outcome(assigns.a)

    assigns =
      assign(assigns,
        id: to_string(g(assigns.a, :id)),
        kicker: kicker,
        take: take,
        verdict: verdict,
        st: PoliankaWeb.Read.Timeline.status(assigns.a),
        at: PoliankaWeb.Read.Timeline.decided_time(assigns.a),
        lines: PoliankaWeb.Read.Timeline.answer_lines(assigns.a),
        # a decided build spec still opens its full spec on click
        pop:
          PoliankaWeb.Components.SpecCard.spec?(stringify(assigns.a)) &&
            pop_url(assigns.a, false, g(assigns.a, :node) || g(assigns.a, :session), g(assigns.a, :topic))
      )

    ~H"""
    <div class={"mnr cline xrow ask-done ask-#{@st} muted"} id={"#{@dom}-#{@id}"} data-pc={"ask:#{@id}"}
      data-pop={@pop} tabindex={@pop && "0"} title={@pop && "Open the full spec"}
      phx-click={!@pop && Phoenix.LiveView.JS.toggle_class("x-open")}>
      <span class="mnr-s">{@kicker}<span :if={@from}> · {@from}</span> · {@take} → <b>{@verdict}</b><span :if={@at} class="ask-at"> · {@at}</span></span>
      <ul :if={length(@lines) > 1} class="ask-lines"><li :for={{q, txt} <- @lines}><span class="q">{q}</span> → {txt}</li></ul>
      <button :if={PoliankaWeb.Controls.SessionCards.withdrawable?(@a)} type="button" class="btn ghost tiny ask-wd"
        phx-click="withdraw" phx-value-ask={@id} phx-value-topic={g(@a, :topic)} phx-target="#sx"
        data-confirm="Withdraw your answer? The agent will be asked again.">Withdraw my answer</button>
    </div>
    """
  end

  defp opt_id(o) when is_binary(o), do: o
  defp opt_id(o), do: to_string(g(o, :id) || g(o, :label) || g(o, :text) || g(o, :value))

  defp opt_label(o) when is_binary(o), do: o
  defp opt_label(o), do: to_string(g(o, :label) || g(o, :text) || g(o, :value) || g(o, :id) || "option")
end
