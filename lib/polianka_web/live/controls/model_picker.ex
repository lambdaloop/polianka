defmodule PoliankaWeb.Controls.ModelPicker do
  @moduledoc """
  Model + thinking picker, one control (port of `_models.html` + the header chip in `session.html`).

  Mount: `<.live_component module={PoliankaWeb.Controls.ModelPicker} id={"mp-" <> @node.id} node={@node} />`

  Assigns:
    * `:id`      (required) component id
    * `:node`    (required) session row map; uses `id`, `model`, `thinking` (atom or string keys)
    * `:read`    (optional) Read module, default `PoliankaWeb.Read`
    * `:actions` (optional) Actions module, default `PoliankaWeb.Actions`
    * `:dom`     (optional) key for its element ids (`msum-`, `mnow-`, `mstate-`), default the node id;
      a second picker for the same node on one page (the topic menu's) sets its own

  The list loads lazily when the `<details>` opens (event `open`), from `Read.models(nid)`, expected
  `{:ok, %{models: [%{provider, id, name, tier, reasoning}], current: ref, effort: lvl, default: ref,
  default_thinking: lvl}}` (a plain list of models is accepted too). `↻ refresh list` calls
  `Read.models(nid, refresh: true)` when that arity exists. Apply calls
  `Actions.set_model(nid, model_ref, thinking)` and shows pending → sent / failed in `#mstate-<nid>`.
  The chip is updated by the parent passing a new `:node` (applied state comes from the session row).
  """
  use Phoenix.LiveComponent
  import PoliankaWeb.Controls.Helpers, except: [model_short: 1]

  @thinks ~w(off minimal low medium high xhigh)

  @impl true
  def mount(socket) do
    {:ok,
     assign(socket,
       loaded: false,
       models: [],
       error: nil,
       state: :idle,
       state_msg: nil,
       loading: false,
       cur: nil,
       dflt: nil,
       dflt_thinking: nil,
       sel_model: nil,
       sel_thinking: nil,
       seen: nil,
       base: nil
     )}
  end

  @impl true
  def update(%{ack_clear: c}, socket), do: {:ok, PoliankaWeb.Ack.clear(socket, c)}

  def update(assigns, socket) do
    prev = Map.get(socket.assigns, :node)
    socket = assign(socket, assigns)
    node = socket.assigns.node
    # `cur` follows the session row (a switch made here or elsewhere), never the row seen when the list loaded
    socket =
      if socket.assigns.loaded and get(node, :model),
        do:
          assign(socket,
            cur: match_ref(get(node, :model), Enum.map(socket.assigns.models, &ref/1)) || get(node, :model)
          ),
        else: socket

    # a node update that reports the model we asked for confirms the switch
    socket =
      if socket.assigns.state in [:pending, :queued] and runs_pick?(socket.assigns, node),
        do: socket |> assign(state: :applied, state_msg: nil) |> PoliankaWeb.Ack.later(:state, :idle),
        else: socket

    # the row moved to something else: jcode applied another switch at its request, so the pick did not run
    socket =
      if socket.assigns.state in [:pending, :queued] and socket.assigns.base != nil and
           row_pair(node) != socket.assigns.base,
         do:
           assign(socket,
             state: :failed,
             state_msg: "the session runs #{row_text(node)}, not #{pick_text(socket.assigns)}"
           ),
         else: socket

    {:ok, end_queued(socket, prev, node)}
  end

  # the row dropped its pick mark (jcode ran the pick, or the turn ended) and did not move: the queued state ends
  # and the chip shows the row (a row that moved was marked failed above)
  defp end_queued(socket, prev, node) do
    if socket.assigns.state == :queued and get(prev, :pick_queued) == true and get(node, :pick_queued) != true,
      do: assign(socket, state: nil, state_msg: nil),
      else: socket
  end

  @impl true
  def handle_event("open", _p, %{assigns: %{loaded: true}} = socket), do: {:noreply, show_row(socket)}
  def handle_event("open", _p, %{assigns: %{loading: true}} = socket), do: {:noreply, socket}
  def handle_event("open", _p, socket), do: {:noreply, load_async(socket, false)}
  def handle_event("refresh", _p, socket), do: {:noreply, load_async(socket, true)}

  def handle_event("change", params, socket) do
    {:noreply,
     assign(socket,
       sel_model: params["model"] || socket.assigns.sel_model,
       sel_thinking: params["thinking"] || socket.assigns.sel_thinking
     )}
  end

  def handle_event("apply", params, socket), do: {:noreply, apply_pick(socket, params)}

  defp apply_pick(socket, params) do
    a = socket.assigns
    model = params["model"] || a.sel_model || a.cur
    picked = blank_to_nil(params["thinking"])
    nid = get(a.node, :id)
    mod = actions_mod(a)
    # same model as the session runs NOW, other thinking level: a thinking switch only (a bare current id has no
    # provider to resend). Compared with the live row, not the list-load `cur`: after deepseek, Opus is a real switch.
    send_model = if same_model?(model, get(a.node, :model)), do: nil, else: model
    thinking = thinking_to_send(picked, get(a.node, :thinking), send_model, a.sel_thinking)

    case safe(fn -> mod.set_model(nid, send_model, thinking) end) do
      {:ok, cmd} ->
        socket =
          assign(socket,
            state: :pending,
            state_msg: nil,
            sel_model: model,
            sel_thinking: thinking || get(a.node, :thinking),
            base: row_pair(a.node)
          )

        # the host's answer says what it now runs: a refusal or another model is shown, never a silent no-op
        socket =
          if is_binary(cmd) and function_exported?(mod, :await_cmd, 3),
            do: start_async(socket, :switch, fn -> mod.await_cmd(nid, cmd, 20_000) end),
            else: socket

        socket

      {:error, r} ->
        assign(socket, state: :failed, state_msg: err_text(r))
    end
  end

  @impl true
  def handle_async(:load, {:ok, res}, socket), do: {:noreply, socket |> assign(loading: false) |> loaded(res, true)}

  def handle_async(:load, {:exit, r}, socket),
    do: {:noreply, socket |> assign(loading: false) |> loaded({:error, r}, true)}

  def handle_async(:switch, {:ok, res}, socket), do: {:noreply, switched(socket, res)}
  def handle_async(:switch, {:exit, r}, socket), do: {:noreply, switched(socket, {:error, r})}

  @doc false
  # the host's answer to set_model / set_thinking_level: `%{"model" => "prov/id", "level" => l, "clamped" => bool}`
  def switched(%{assigns: %{state: :pending} = a} = socket, res) do
    case res do
      {:ok, %{} = d} -> replied(socket, a, d)
      {:ok, _} -> socket
      {:error, r} -> assign(socket, state: :failed, state_msg: err_text(r))
    end
  end

  def switched(socket, _), do: socket

  defp replied(socket, a, d) do
    l = d["level"]

    case mismatch(a, d["model"], l) do
      nil ->
        # a busy session applies it before its next request: the chip keeps the pick until the row confirms
        if d["queued"] == true do
          assign(socket, state: :queued)
        else
          # applied: the chip takes the level jcode runs (minimal runs low where the provider has no minimal),
          # then the row confirms it (here if the row already has it, else update/2 when it arrives)
          socket |> assign(sel_thinking: l || a.sel_thinking) |> confirm_row()
        end

      msg ->
        assign(socket, state: :failed, state_msg: msg)
    end
  end

  # what jcode runs differs from the pick: another model, or another level (nil when it matches)
  defp mismatch(a, m, l) do
    cond do
      is_binary(m) and not same_model?(m, a.sel_model) ->
        "the session still runs #{model_short(m)}#{if l, do: " · #{l}"}"

      is_binary(l) and is_binary(a.sel_thinking) and not runs_as?(a.sel_thinking, l) ->
        "#{model_short(m || a.sel_model)} runs thinking #{l}, not #{a.sel_thinking}"

      true ->
        nil
    end
  end

  # jcode runs `low` where a provider has no `minimal` level (lib/polianka/jcode/catalog.ex apply_thinking)
  defp runs_as?(pick, l), do: pick == l or (pick == "minimal" and l == "low")

  defp confirm_row(socket) do
    a = socket.assigns
    node = a.node

    if runs_pick?(a, node),
      do: socket |> assign(state: :applied, state_msg: nil) |> PoliankaWeb.Ack.later(:state, :idle),
      else: socket
  end

  # the row runs the pick: the same model and the level (a minimal pick runs as low where a provider has no minimal)
  defp runs_pick?(a, node),
    do:
      same_model?(get(node, :model), a.sel_model) and
        (is_nil(a.sel_thinking) or get(node, :thinking) == a.sel_thinking or
           runs_as?(a.sel_thinking, get(node, :thinking)))

  defp row_pair(node), do: {get(node, :model), get(node, :thinking)}
  defp row_text(node), do: level_text(get(node, :model), get(node, :thinking))
  defp pick_text(a), do: level_text(a.sel_model, a.sel_thinking)

  defp level_text(m, l) do
    case blank_to_nil(l) do
      nil -> model_short(m)
      l -> "#{model_short(m)} · #{l}"
    end
  end

  # The list never blocks the page: a cached catalog (any age) shows at once, the live one replaces it when it
  # arrives. Before, `open` waited for the session's get_available_models answer (up to 6 s, 16 s on refresh).
  defp load_async(socket, refresh) do
    a = socket.assigns
    nid = get(a.node, :id)
    mod = read_mod(a)
    cached = if not refresh and function_exported?(mod, :models_cached, 1), do: safe(fn -> mod.models_cached(nid) end)

    socket =
      case cached do
        {:ok, v} when v != nil -> loaded(socket, {:ok, v}, false)
        _ -> socket
      end

    fetch = fn ->
      safe(if(refresh, do: 16_000, else: 6_000), fn ->
        if refresh and function_exported?(mod, :models, 2), do: mod.models(nid, refresh: true), else: mod.models(nid)
      end)
    end

    # a connected LiveView fetches in the background; a disconnected socket (a static render, tests) waits
    if socket.transport_pid,
      do: start_async(assign(socket, loading: true), :load, fetch),
      else: loaded(socket, fetch.(), true)
  end

  # `keep_sel`: a fresh list arriving after a cached one keeps what Lili already picked
  defp loaded(socket, res, keep_sel) do
    a = socket.assigns

    case res do
      {:ok, v} ->
        {models, info} = if is_list(v), do: {v, %{}}, else: {get(v, :models, []), v}
        refs = Enum.map(models, &ref/1)
        cur = match_ref(get(a.node, :model) || get(info, :current), refs) || get(a.node, :model) || get(info, :current)

        socket =
          assign(socket,
            loaded: true,
            error: get(info, :error),
            models: models,
            cur: cur,
            dflt: get(info, :default),
            dflt_thinking: get(info, :default_thinking)
          )

        if keep_sel and a.loaded,
          do: socket,
          else:
            assign(socket,
              sel_model: cur,
              sel_thinking: get(a.node, :thinking),
              seen: {get(a.node, :model), get(a.node, :thinking)}
            )

      # a failed refresh behind a shown (cached) list keeps the list and says why
      {:error, r} ->
        if a.loaded, do: assign(socket, error: err_text(r)), else: assign(socket, loaded: false, error: err_text(r))
    end
  end

  @doc false
  def ref(m) do
    p = get(m, :provider)
    id = get(m, :id)
    if p, do: "#{p}/#{id}", else: to_string(id)
  end

  defp blank_or(v, d) when v in [nil, ""], do: d
  defp blank_or(v, _), do: v

  # jcode names a session's model with its provider in front ("claude:claude-sonnet-5-5"), the list names it
  # "claude/claude-sonnet-5-5". The chip, the Now line and the current row show and compare the bare name.
  @model_providers ~w(anthropic anthropic-api claude claude-api claude-oauth openai openai-api openai-oauth copilot
                      gemini google antigravity cursor bedrock openrouter)
  defp model_short(m), do: m |> bare_model() |> PoliankaWeb.Controls.Helpers.model_short()

  defp bare_model(m) when is_binary(m) do
    case String.split(m, ":", parts: 2) do
      [p, rest] when p in @model_providers -> rest
      _ -> m
    end
  end

  defp bare_model(m), do: m

  defp same_model?(a, b), do: a == b or (is_binary(a) and is_binary(b) and model_short(a) == model_short(b))

  # a level Lili changed is an explicit pick. A model switch with the level left as shown sends none, so the session
  # keeps its stored level for the new model (re-sent only when valid for it). The picker never re-sends a shown level.
  defp thinking_to_send(picked, runs, send_model, sel) do
    cond do
      picked && picked != runs -> picked
      send_model != nil -> nil
      true -> picked || sel || runs
    end
  end

  # a reopened picker shows the session's row again when the row moved since the picker last saw it (a switch from
  # elsewhere, a queued pick that landed, a restart), so the form never re-sends a stale model or level
  defp show_row(socket) do
    a = socket.assigns
    row = {get(a.node, :model), get(a.node, :thinking)}

    if a.state in [:pending, :queued] or a.seen == row do
      socket
    else
      cur = match_ref(get(a.node, :model), Enum.map(a.models, &ref/1)) || get(a.node, :model)
      assign(socket, cur: cur, sel_model: cur, sel_thinking: get(a.node, :thinking), seen: row)
    end
  end

  # the session row may carry "claude-opus-4" while the list says "anthropic/claude-opus-4"
  defp match_ref(nil, _), do: nil

  defp match_ref(m, refs) do
    Enum.find(refs, &(&1 == m)) || Enum.find(refs, &(model_short(&1) == model_short(m)))
  end

  @doc false
  # providers in first-seen order (the catalog's own order, current provider first), models in catalog order
  def groups(models) do
    models
    |> Enum.with_index()
    |> Enum.group_by(fn {m, _} -> to_string(get(m, :provider) || "other") end)
    |> Enum.sort_by(fn {_, [{_, i} | _]} -> i end)
    |> Enum.map(fn {p, l} -> {p, Enum.map(l, &elem(&1, 0))} end)
  end

  @provs %{
    "anthropic" => "Anthropic",
    "claude" => "Anthropic",
    "openai" => "OpenAI",
    "openai-codex" => "OpenAI (Codex)",
    "deepseek" => "DeepSeek",
    "google" => "Google",
    "gemini" => "Google",
    "openrouter" => "OpenRouter",
    "xai" => "xAI"
  }
  @doc false
  def prov_label(p), do: Map.get(@provs, p, p)

  @doc "Readable model name: the catalog's name, or one made from a bare id (claude-opus-5-5 → Claude Opus 5.5)."
  def label(m) do
    id = to_string(get(m, :id) || "")
    name = get(m, :name)
    if is_binary(name) and name != "" and name != id, do: name, else: pretty(id)
  end

  @upper ~w(gpt glm o1 o3 o4)
  @doc false
  def pretty(id) do
    id
    |> String.split(["-", "_"], trim: true)
    |> Enum.reduce([], fn w, acc ->
      case acc do
        [prev | rest] when w != "" -> if digits?(w) and digits?(prev), do: [prev <> "." <> w | rest], else: [w | acc]
        _ -> [w | acc]
      end
    end)
    |> Enum.reverse()
    |> Enum.map(fn w -> if w in @upper, do: String.upcase(w), else: String.capitalize(w) end)
    |> Enum.join(" ")
    |> String.replace(~r/^GPT (\d)/, "GPT-\\1")
    |> String.replace("Deepseek", "DeepSeek")
  end

  defp digits?(w), do: w =~ ~r/^\d+(\.\d+)?$/

  # "$".."$$$" cost tiers are shown; a subscription's "free" says nothing
  defp tier(m) do
    case get(m, :tier) do
      t when is_binary(t) and t not in ["", "free"] -> " · #{t}"
      _ -> ""
    end
  end

  # optimistic chip: from the click until the row runs the pick, the chip shows what was picked (pending at once).
  # A busy session holds a pick for its next request: it is labelled "pending: applies after the running tool returns"
  # (queued_text/1) until the row runs it (update/2). A refusal, or another switch on the row, turns the chip
  # back to what jcode runs.
  defp shown(%{state: s} = a) when s in [:pending, :queued],
    do: {a.sel_model || get(a.node, :model), a.sel_thinking || get(a.node, :thinking)}

  defp shown(a), do: {get(a.node, :model), get(a.node, :thinking)}

  # the busy label while a busy session holds the pick: the local pick (state :queued), or the row's pick_queued mark,
  # which the edge sets when jcode parks the pick and clears it when jcode runs it (any client's pick shows too)
  defp queued_text(%{state: :queued}), do: busy_label()
  defp queued_text(%{node: node}) when is_map(node), do: if(get(node, :pick_queued) == true, do: busy_label())
  defp queued_text(_), do: nil

  defp busy_label, do: "pending: applies after the running tool returns"

  defp blank_to_nil(""), do: nil
  defp blank_to_nil(v), do: v

  # The selector starts on the level the session runs, whatever it is: a level outside the known list ("max")
  # gets its own option and a session without a level gets an "unchanged" one, so Apply never sends "off" by default.
  defp think_options(level) when is_binary(level) and level != "" do
    if level in @thinks, do: @thinks, else: @thinks ++ [level]
  end

  defp think_options(_), do: [""] ++ @thinks

  defp a_think(a), do: blank_to_nil(a.sel_thinking) || get(a.node, :thinking)

  @impl true
  def render(assigns) do
    refs = Enum.map(assigns.models, &ref/1)
    {model, thinking} = shown(assigns)

    assigns =
      assign(assigns,
        form: Map.get(assigns, :form),
        thinks: think_options(a_think(assigns)),
        sel_think: a_think(assigns) || "",
        nid: get(assigns.node, :id),
        dom: Map.get(assigns, :dom) || get(assigns.node, :id),
        model: model,
        thinking: thinking,
        now_model: get(assigns.node, :model),
        now_thinking: get(assigns.node, :thinking),
        cur_listed: assigns.cur in refs,
        queued: queued_text(assigns)
      )

    picker(assigns)
  end

  defp picker(assigns) do
    ~H"""
    <%!-- keep the browser-owned `open` across patches (list load, select change), else the picker snaps shut --%>
    <details class="modelsel" id={@id} phx-hook="MpOpen" phx-click="open" phx-target={@myself} phx-mounted={Phoenix.LiveView.JS.ignore_attributes(["open"])}>
      <summary class="chip model" title="change model or thinking level">
        <span id={"msum-#{@dom}"}><span class="mfull">{model_short(@model)} · {blank_or(@thinking, "default thinking")} ▾<span :if={@queued} class="mp-queued"> · {@queued}</span><span :if={@state in [:pending, :queued]} class="mp-applying" title="applying" aria-hidden="true"> ◌</span></span><span class="mshort" aria-hidden="true">⚙</span><span class="mmid">{model_short(@model)} ▾</span></span>
      </summary>
      <div class="models muted small" phx-click={nil}>
        <div :if={@error} class="warn mp-err" title={@error}>{@error}</div>
        <div :if={!@loaded and !@error} class="skeleton w60"></div>
        <%!-- inside the composer <form> a nested <form> is dropped by the browser: there the fields join an
             outer `<form id={@form}>` (see form_shell/1) through the `form` attribute --%>
        <.mp_wrap :if={@loaded} form={@form} myself={@myself} id={"mpf-#{@id}"}>
          <.mp_now nid={@dom} model={@now_model} thinking={@now_thinking} myself={@myself} />
          <.mp_list dom={@dom} models={@models} cur={@cur} dflt={@dflt} sel={@sel_model} form={@form} />
          <div class="mp-row">
            <select name="thinking" form={@form} data-mp-think aria-label="thinking level">
              <option :for={l <- @thinks} value={l} selected={l == @sel_think}>{if l == "", do: "unchanged", else: l}{if l == @dflt_thinking, do: " · default"}</option>
            </select>
            <button type="submit" form={@form} class="btn primary" phx-disable-with="Apply">Apply</button>
          </div>
          <.mp_state nid={@dom} state={@state} state_msg={@state_msg} queued={@queued} />
        </.mp_wrap>
      </div>
    </details>
    """
  end

  attr :dom, :string, required: true
  attr :models, :list, required: true
  attr :cur, :any, default: nil
  attr :dflt, :any, default: nil
  attr :sel, :any, default: nil
  attr :form, :string, default: nil

  # type to filter (model_filter.js): the rows are rendered once per list (the list's id carries its version, so a new
  # list replaces it); filtering, the highlight and the picked mark are the browser's until then. The pick travels in
  # the hidden `model` field, so Apply and the composer shell form post `model` as before. The search box belongs to
  # no form: typing never posts and Enter never applies.
  defp mp_list(assigns) do
    refs = Enum.map(assigns.models, &ref/1)

    assigns =
      assign(assigns,
        groups: groups(assigns.models),
        cur_m: Enum.find(assigns.models, &(ref(&1) == assigns.cur)),
        ver: :erlang.phash2({refs, assigns.cur, assigns.dflt})
      )

    ~H"""
    <div class="mp-pick" id={"mpk-#{@dom}"} phx-hook="ModelFilter">
      <input type="hidden" name="model" form={@form} value={@sel} data-mp-model />
      <div id={"mpq-#{@dom}"} class="mp-q" phx-update="ignore">
        <input type="search" class="mp-search" form={"mp-noform-#{@dom}"} placeholder={"Search #{length(@models)} models"} aria-label="search models" autocomplete="off" spellcheck="false" enterkeyhint="done" />
      </div>
      <div id={"mpl-#{@dom}-#{@ver}"} class="mp-list" role="listbox" aria-label="models" phx-update="ignore">
        <div :if={@cur} class="mp-grp" data-g="current">
          <div class="mp-gh">Current</div>
          <.mp_row :if={@cur_m} m={@cur_m} sel={@sel} cur={@cur} dflt={@dflt} />
          <div :if={!@cur_m} class={["mp-opt", @sel == @cur && "on"]} role="option" data-ref={@cur} data-q={String.downcase(to_string(@cur))}>
            <span class="mp-l">{model_short(@cur)} · current (not in the available list)</span>
          </div>
        </div>
        <div class="mp-grp" data-g="recent" hidden><div class="mp-gh">Recent</div></div>
        <div :for={{prov, ms} <- @groups} class="mp-grp" data-g="p" data-p={prov}>
          <div class="mp-gh">{prov_label(prov)}</div>
          <.mp_row :for={m <- ms} m={m} sel={@sel} cur={@cur} dflt={@dflt} />
        </div>
        <div class="mp-none" hidden>No model matches</div>
      </div>
    </div>
    """
  end

  attr :m, :any, required: true
  attr :sel, :any, default: nil
  attr :cur, :any, default: nil
  attr :dflt, :any, default: nil

  defp mp_row(assigns) do
    assigns = assign(assigns, r: ref(assigns.m))

    ~H"""
    <div class={["mp-opt", @r == @sel && "on"]} role="option" aria-selected={to_string(@r == @sel)} data-ref={@r} data-q={query_text(@m)} data-reasoning={if get(@m, :reasoning) == false, do: "0"}>
      <span class="mp-l">{label(@m)}{tier(@m)}{if @r == @cur, do: " · current"}{if @r == @dflt, do: " · default"}</span>
      <span class="mp-id">{get(@m, :id)}</span>
      <span class="mp-tag">{prov_label(to_string(get(@m, :provider) || "other"))}</span>
    </div>
    """
  end

  @doc "What the filter matches a model row against: its readable name, id and provider, lower case."
  def query_text(m) do
    p = to_string(get(m, :provider) || "")
    Enum.join([label(m), get(m, :id), p, prov_label(p)], " ") |> String.downcase()
  end

  attr :nid, :string, required: true
  attr :model, :any, default: nil
  attr :thinking, :any, default: nil
  attr :myself, :any, required: true

  defp mp_now(assigns) do
    ~H"""
    <div class="mp-now small muted" id={"mnow-#{@nid}"}>
      Now: <b>{model_short(@model)}<span :if={@thinking}> · {@thinking}</span></b>
      <button type="button" class="btn sm" phx-click="refresh" phx-target={@myself} phx-disable-with="…" title="Ask jcode to re-discover every provider's models">↻ refresh list</button>
    </div>
    """
  end

  attr :nid, :string, required: true
  attr :state, :atom, default: nil
  attr :state_msg, :any, default: nil
  attr :queued, :any, default: nil

  defp mp_state(assigns) do
    ~H"""
    <div id={"mstate-#{@nid}"} class={"mstate #{@state}"} aria-live="polite">
      <span :if={@state in [:pending, :queued]} title="applying">◌</span>
      <span :if={@queued} class="mp-queued">{@queued}</span>
      <span :if={@state == :applied}>✓</span>
      <span :if={@state == :failed} class="warn">failed: {@state_msg}</span>
    </div>
    """
  end

  attr :form, :string, default: nil
  attr :id, :string, required: true
  attr :myself, :any, required: true
  slot :inner_block, required: true

  defp mp_wrap(%{form: nil} = assigns) do
    ~H"""
    <form id={@id} class="mp" data-mp phx-change="change" phx-submit="apply" phx-target={@myself}>{render_slot(@inner_block)}</form>
    """
  end

  defp mp_wrap(assigns) do
    ~H"""
    <div class="mp" data-mp>{render_slot(@inner_block)}</div>
    """
  end

  @doc """
  The empty form the picker's fields submit through when the picker sits inside another form (the composer):
  render it outside that form with the same `form` id the picker got and `target` = the picker's DOM id.
  """
  attr :id, :string, required: true
  attr :target, :string, required: true

  def form_shell(assigns) do
    ~H"""
    <form id={@id} class="mp-shell" hidden phx-change="change" phx-submit="apply" phx-target={@target}></form>
    """
  end
end
