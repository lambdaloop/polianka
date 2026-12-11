defmodule PoliankaWeb.SessionLive.AskComponents do
  @moduledoc """
  Ask cards of the session page: the open ask with its answer buttons / question form
  (`ask_card/1`, port of _ask_card.html) and the muted one-line outcome of a decided ask
  (`ask_outcome/1`). `PoliankaWeb.SessionLive.Components` delegates to these.
  """
  use Phoenix.Component
  import PoliankaWeb.Components.Data, only: [g: 2]
  alias Polianka.Asks.AnswerCheck
  alias PoliankaWeb.Read.Timeline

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
        <p :if={@q not in [nil, ""] and @q != @take and @qset == []} class="ask-q">{@q}</p>
        <.ask_qset :if={@status == "open" and @qset != []} dom={@dom} id={@id} node={@node} atid={@atid} qset={@qset} partial={@partial} />
        <div :if={@status == "open" and @qset == [] and @access} class="opts row">
          <button :for={o <- @opts} type="button" class="btn" phx-click="answer" phx-value-ask={@id}
            phx-value-answer={opt_id(o)} phx-value-node={@node} phx-value-topic={@atid} title={g(o, :consequence)}>{opt_label(o)}</button>
          <.live_component :if={@edit} module={PoliankaWeb.Controls.AccessEditor} id={"#{@dom}-acc-#{@id}"} ask={@a} />
        </div>
        <.ask_rows :if={@status == "open" and @qset == [] and not @access and @opts != []} id={@id} node={@node} atid={@atid}
          opts={@opts} recs={@recs} free={@free} />
        <div :if={@status == "open" and @gopts != []} class="ask-always" data-ask-always>
          <span class="aa-k">Always allow</span>
          <span class="aa-btns"><button :for={o <- @gopts} type="button" class="btn sm ghost" phx-click="answer" phx-value-ask={@id}
            phx-value-answer={opt_id(o)} phx-value-node={@node} phx-value-topic={@atid} title={g(o, :consequence)}>{opt_label(o)}</button></span>
          <span :if={@allows} class="aa-allows small muted" title="what this allows">{@allows}</span>
        </div>
        <div :if={@status == "open" and @grant_ref} class="small muted">grant {@grant_ref} did not cover this.</div>
        <.ask_free :if={@status == "open" and @qset == [] and (@access or @opts == [])} id={@id} node={@node} atid={@atid} />
      </div>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :node, :any, default: nil
  attr :atid, :any, default: nil
  attr :opts, :list, required: true
  attr :recs, :list, default: []
  attr :free, :boolean, default: true

  # one question: big rows, the recommended one first with its label and reason; a tap answers
  defp ask_rows(assigns) do
    assigns = assign(assigns, opts: rec_first(assigns.opts, assigns.recs), why: rec_line(assigns.opts, assigns.recs))

    ~H"""
    <div class="qc-one">
      <div :if={@why} class="qc-why">★ <b>Recommended:</b> {@why}</div>
      <div class="qc-rows">
        <button :for={o <- @opts} type="button" class={["qc-row", opt_id(o) in @recs && "recr"]} phx-click="answer"
          phx-value-ask={@id} phx-value-answer={opt_id(o)} phx-value-node={@node} phx-value-topic={@atid}>
          <b>{opt_label(o)}</b><span :if={opt_id(o) in @recs} class="rec">Recommended</span>
          <span :if={g(o, :consequence) not in [nil, ""]} class="cons">{g(o, :consequence)}</span>
        </button>
      </div>
      <details :if={@free} class="qc-ownd">
        <summary class="qc-row ghost">✎ In my own words…</summary>
        <.ask_free id={@id} node={@node} atid={@atid} />
      </details>
    </div>
    """
  end

  attr :dom, :string, required: true
  attr :id, :string, required: true
  attr :node, :any, default: nil
  attr :atid, :any, default: nil
  attr :qset, :list, required: true
  attr :partial, :boolean, default: false

  # several questions, one form: big rows (hidden radios/checkboxes), recommended picks already chosen,
  # optional questions easy to skip, own words only when asked for, one Answer
  defp ask_qset(assigns) do
    ~H"""
    <form phx-submit="answer" class="ask-qset qc-set" id={"#{@dom}-qs-#{@id}"}>
      <input type="hidden" name="ask" value={@id} />
      <input :if={@node} type="hidden" name="node" value={@node} />
      <input :if={@atid} type="hidden" name="topic" value={@atid} />
      <.qc_body :for={{qq, i} <- Enum.with_index(@qset, 1)} {question_assigns(qq, i, @partial)} />
      <div class="qc-bar"><span class="qc-cnt">{bar_text(@qset, @partial)}</span><button class="btn primary qc-go">Answer</button></div>
    </form>
    """
  end

  defp qc_body(assigns) do
    ~H"""
    <div class="qc-q" data-q={@qid}>
    <div class="qc-qh"><span class="qc-n">{@i}</span><span class="qc-qt">{@text}</span><span :if={@optional} class="qc-opt-l">optional</span></div>
    <div :if={@qwhy} class="qc-qwhy">{@qwhy}</div>
    <div :if={@why} class="qc-why">★ <b>Recommended:</b> {@why}</div>
    <div class="qc-rows">
      <label :for={o <- @opts} class={["qc-row", opt_id(o) in @recs && "recr"]}>
        <input type={@type} name={@name} value={opt_id(o)} checked={opt_id(o) in @recs} />
        <b>{opt_label(o)}</b><span :if={opt_id(o) in @recs} class="rec">Recommended</span>
        <span :if={g(o, :consequence) not in [nil, ""]} class="cons">{g(o, :consequence)}</span>
      </label>
      <label :if={@optional and @opts != [] and @type == "radio"} class="qc-row ghost">
        <input type="radio" name={@name} value="" checked={@recs == []} />Skip this one
      </label>
      <label :if={@free and @opts != []} class="qc-row ghost qc-own">
        <input :if={@type == "radio"} type="radio" name={@name} value="" /><input :if={@type != "radio"} type="checkbox" />✎ In my own words…
      </label>
      <input :if={@free} type="text" class={["qc-txt", @opts == [] && "show"]} name={"answers[#{@qid}][text]"}
        placeholder={if @opts == [], do: "Your answer…", else: "In your own words…"} autocomplete="off" aria-label="Your own answer" />
    </div>
    </div>
    """
  end

  defp question_assigns(q, i, partial) do
    qid = AnswerCheck.question_id(q, i)
    opts = qopts(q)
    recs = rec_ids(g(q, :recommended))
    multi = g(q, :multi) in [true, 1]

    %{
      i: i,
      qid: qid,
      text: g(q, :question) || g(q, :q) || qid,
      qwhy: present(g(q, :why)),
      opts: rec_first(opts, recs),
      recs: recs,
      why: rec_line(opts, recs),
      optional: partial and g(q, :skip) not in [false, 0],
      free: g(q, :allow_free_text) not in [false, 0],
      type: if(multi, do: "checkbox", else: "radio"),
      name: if(multi, do: "answers[#{qid}][options][]", else: "answers[#{qid}][option]")
    }
  end

  # the bar under a question set: what one tap on Answer sends
  defp bar_text(qs, partial) do
    recs = Enum.count(qs, &(rec_ids(g(&1, :recommended)) != []))
    opt = if partial, do: Enum.count(qs, &(g(&1, :skip) not in [false, 0])), else: 0

    [recs > 0 && "Recommended picks are chosen", opt > 0 && "#{opt} optional"]
    |> Enum.filter(& &1)
    |> case do
      [] -> "#{length(qs)} questions"
      l -> Enum.join(l, " · ")
    end
  end

  defp rec_ids(nil), do: []
  defp rec_ids(l) when is_list(l), do: l |> Enum.map(&to_string/1) |> Enum.reject(&(&1 == ""))
  defp rec_ids(v) when is_binary(v), do: if(String.trim(v) == "", do: [], else: [v])
  defp rec_ids(_), do: []

  defp rec_first(opts, []), do: opts
  defp rec_first(opts, recs), do: Enum.sort_by(opts, &if(opt_id(&1) in recs, do: 0, else: 1))

  # "Label · its consequence" of the (first) recommended option, nil without one
  defp rec_line(opts, recs) do
    case Enum.find(opts, &(opt_id(&1) in recs)) do
      nil -> nil
      o -> Enum.join(Enum.filter([opt_label(o), present(g(o, :consequence))], & &1), " · ")
    end
  end

  defp present(v) when is_binary(v), do: if(String.trim(v) == "", do: nil, else: v)
  defp present(_), do: nil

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
    access? = to_string(g(a, :irreversible_class)) == "access"
    {edit?, gopts, opts} = split_opts(first_options(a, qs), access?)

    node = g(a, :node) || g(a, :session)
    tid = assigns.tid || g(a, :topic)

    assigns
    |> assign(answer_assigns(a, qs))
    |> assign(status_assigns(a))
    |> assign(
      id: to_string(g(a, :id)),
      take: g(a, :takeaway),
      q: first_question(a, qs),
      qset: qset,
      partial: g(a, :allow_partial) in [true, 1],
      opts: opts,
      gopts: gopts,
      allows: g(g(a, :gate) || %{}, :allows),
      grant_ref: g(a, :grant_ref),
      node: node && to_string(node),
      atid: tid && to_string(tid),
      edit: edit?,
      access: access?,
      # Start / access-request card: click opens the full popup (PoliankaWeb.StartCardController)
      pop: pop_url(a, access?, node, tid)
    )
  end

  defp first_question(a, qs),
    do: g(a, :question) || qs |> List.first() |> then(&(g(&1, :question) || g(&1, :q)))

  defp first_options(a, qs),
    do: json_list(g(a, :options) || qs |> List.first() |> then(&(g(&1, :options) || [])))

  defp status_assigns(a) do
    status = to_string(g(a, :status) || "open")
    kind = Timeline.kind(a)
    [status: status, kind: kind, kicker: Timeline.kicker(kind, status == "open")]
  end

  # the recommended pick(s) of a one-question card and whether own words are allowed
  defp answer_assigns(a, qs) do
    first = List.first(qs) || %{}
    [recs: rec_ids(g(a, :recommended) || g(first, :recommended)), free: g(a, :allow_free_text) not in [false, 0]]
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
    {kicker, take, verdict} = Timeline.outcome(assigns.a)

    assigns =
      assign(assigns,
        id: to_string(g(assigns.a, :id)),
        kicker: kicker,
        take: take,
        verdict: verdict,
        st: Timeline.status(assigns.a),
        at: Timeline.decided_time(assigns.a),
        lines: Timeline.answer_lines(assigns.a),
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

  defp opt_id(o), do: AnswerCheck.option_id(o)

  defp opt_label(o) when is_binary(o), do: o
  defp opt_label(o), do: to_string(g(o, :label) || g(o, :text) || g(o, :value) || g(o, :id) || "option")
end
