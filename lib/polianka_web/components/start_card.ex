defmodule PoliankaWeb.Components.StartCard do
  @moduledoc """
  The full Start / access-request card shown in a popup (port of the TS hub's `_access_card.html`,
  `_plain_access.html`, `_eff_access.html`, `access.py` plain wording and `proposals.py card_info`).

  Pure view model: `view/2` takes an ask row (an `irreversible_class: "access"` ask; `access.op` is
  "start" for a spawn approval or "request" for an access request) plus its proposal row, the
  session's effective access and names, and returns everything `popup/1` renders. `load/2` reads
  those rows through `PoliankaWeb.Read`.
  """
  use Phoenix.Component
  alias PoliankaWeb.Components.StartCard.PlainAccess
  alias PoliankaWeb.Read

  # ---------------------------------------------------------------- loading

  @doc "Ask `aid` (via `node:` or `topic:`) with its proposal and effective access, as a view map."
  def load(aid, opts) do
    with {:ok, ask} <- Read.ask(aid, opts) do
      ask = decode_row(ask)
      ac = ask["access"] || %{}

      if to_string(ask["irreversible_class"]) != "access" do
        {:error, :not_access}
      else
        tid = ask["topic"] || opts[:topic]
        pid = (prop_ref(ac) || %{})["id"]

        prop =
          with true <- is_binary(pid) and is_binary(tid),
               {:ok, l} <- PoliankaWeb.Read.Select.table(tid, "proposals") do
            Enum.find(l, &(&1["id"] == pid))
          else
            _ -> nil
          end

        sid = ac["session"] || ask["session"]
        sess = with true <- is_binary(sid), {:ok, s} <- Read.node(sid), do: s, else: (_ -> nil)
        author = with {:ok, s} <- Read.node(ask["node"]), do: s, else: (_ -> nil)

        {:ok,
         view(ask,
           proposal: prop,
           effective_access: jdec((sess || %{})["effective_access"]),
           node_name: (author || %{})["name"],
           author_name: (author || %{})["name"]
         )}
      end
    end
  end

  # ---------------------------------------------------------------- view model

  @field_label %{
    "task_md" => "task",
    "model" => "model",
    "thinking" => "thinking",
    "settings" => "settings",
    "role" => "role",
    "access" => "access",
    "done_when" => "done when",
    "title" => "title",
    "effort" => "effort",
    "context" => "context"
  }

  @doc """
  View map of an access ask. opts: `proposal:` (proposals row or nil), `effective_access:` (the session's;
  falls back to `access.effective_access`), `node_name:`, `author_name:`.
  """
  def view(ask, opts \\ []) do
    a = decode_row(ask)
    ac = a["access"] || %{}
    op = ac["op"] || "start"
    pp = prop_info(prop_ref(ac), opts[:proposal], opts[:author_name])
    fl = pp && pp.full
    {mode, label} = kind_and_label(fl, ac)
    opts_l = jdec(a["options"]) || []

    %{
      id: to_string(a["id"]),
      node: a["node"],
      topic: a["topic"],
      status: to_string(a["status"] || "open"),
      op: op,
      request?: op == "request",
      name: ac["session_name"] || opts[:node_name] || a["node"],
      href: "/n/#{ac["session"] || a["node"]}",
      mode: mode,
      label: label,
      takeaway: a["takeaway"],
      meta: meta(fl, ac, label),
      prop: pp,
      why: ac["why"],
      eff: opts[:effective_access] || ac["effective_access"],
      options: Enum.map(opts_l, &option_view/1)
    }
    |> Map.merge(request_fields(op, fl, ac, mode))
    |> Map.merge(full_fields(fl, ac))
  end

  # fields read from the proposal's full body, falling back to the ask's own payload
  defp full_fields(fl, ac) do
    fl = fl || %{}
    title = fl["title"]

    %{
      task: fl["task_md"] || ac["task"],
      done_when: fl["done_when"] || [],
      cwd: (fl["access"] || ac["proposed"] || %{})["cwd"] || ".",
      title: if(title && title != (ac["session_name"] || ""), do: title)
    }
  end

  defp request_fields("request", _fl, ac, mode) do
    %{
      access: ac["proposed"] && plain(ac["proposed"], mode),
      adds: added(ac, mode),
      now_line: ac["current"] && line(ac["current"], mode)
    }
  end

  defp request_fields(_op, fl, ac, mode) do
    %{access: plain((fl && fl["access"]) || ac["proposed"] || %{}, mode), adds: [], now_line: nil}
  end

  # `mode` stays the legacy-derived kind the access wording is keyed by; `label` is what the card shows
  defp kind_and_label(fl, ac) do
    mode = (fl && fl["mode"]) || ac["mode"]
    stored = (fl && fl["settings"]) || ac["settings"]

    if mode || stored do
      set = Polianka.Settings.of_row(%{"mode" => mode, "settings" => stored})
      {Polianka.Settings.family(set), Polianka.Settings.summary(set)}
    else
      {nil, nil}
    end
  end

  defp option_view(o) do
    %{id: opt(o, "id"), label: opt(o, "label") || opt(o, "id"), consequence: opt(o, "consequence")}
  end

  defp opt(o, k) when is_map(o), do: o[k]
  defp opt(o, "id") when is_binary(o), do: o
  defp opt(o, "label") when is_binary(o), do: o
  defp opt(_, _), do: nil

  defp meta(fl, ac, label) do
    f = fn k -> (fl && fl[k]) || ac[k] end

    [
      label || "session",
      f.("role"),
      model_short(f.("model")),
      f.("thinking"),
      fl && fl["effort"] && "effort #{fl["effort"]}",
      fl && fl["context"] && "context #{fl["context"]}"
    ]
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.join(" · ")
  end

  def model_short(m) when m in [nil, ""], do: "default model"
  def model_short(m), do: m |> to_string() |> String.split("/", parts: 2) |> List.last()

  @doc """
  The card's proposal reference as a map. TS roots write `access.proposal` as
  `%{"id", "version", "sha"}`; the Elixir core writes the bare proposal id (the version is
  then the proposal row's newest).
  """
  def prop_ref(%{"proposal" => %{} = ref}), do: ref

  def prop_ref(%{"proposal" => id} = ac) when is_binary(id) and id != "",
    do: %{"id" => id, "version" => ac["proposal_version"], "sha" => ac["proposal_sha"]}

  def prop_ref(_), do: nil

  @doc "The proposal block (`card_info`): version chip, diff vs the previous version, full body of the shown version."
  def prop_info(ref, row, author_name \\ nil)
  def prop_info(ref, _row, _) when not is_map(ref), do: nil

  def prop_info(ref, row, author_name) do
    row = row && decode_row(row)
    vers = (row && row["versions"]) || []
    cur = current_version(vers, row, ref)
    prev = vers |> Enum.reverse() |> Enum.find(&((&1["version"] || 0) < (cur["version"] || 0)))
    pb = (prev && prev["body"]) || %{}
    cb = cur["body"] || %{}
    changed = non_empty(cur["changed"]) || if(prev, do: changed_fields(pb, cb), else: [])
    changed = non_empty(changed) || ref["changed"] || []
    rows = if prev, do: line_diff(pb["task_md"], cb["task_md"]), else: []
    {fields, done_diff, access_diff} = if prev, do: field_diffs(pb, cb), else: {[], %{add: [], rm: []}, []}

    %{
      id: ref["id"],
      version: cur["version"] || 1,
      sha: ref["sha"] || cur["sha"],
      prev_version: prev && prev["version"],
      changed_labels: Enum.map(changed, &Map.get(@field_label, &1, &1)),
      stats: %{plus: Enum.count(rows, &(elem(&1, 0) == "+")), minus: Enum.count(rows, &(elem(&1, 0) == "-"))},
      rows: Enum.reject(rows, &(elem(&1, 0) == " ")),
      fields: fields,
      done_diff: done_diff,
      access_diff: access_diff,
      summary: if(prev, do: summary(rows, fields, done_diff, access_diff), else: []),
      was: was_notes(access_diff),
      added: added_lines(rows),
      removed?: Enum.any?(rows, &(elem(&1, 0) == "-")),
      n_versions: length(vers),
      revising: Polianka.Projection.Proposals.revising?(row, DateTime.utc_now()),
      author_name: author_name || "the author",
      full: if(cb["task_md"] || cb["access"] || cb["done_when"], do: cb)
    }
  end

  defp added_lines(rows) do
    rows
    |> Enum.filter(&(elem(&1, 0) == "+"))
    |> Enum.map(&String.trim(elem(&1, 1)))
    |> Enum.reject(&(&1 == ""))
    |> MapSet.new()
  end

  # the version the card shows: the referenced one, else the newest, else what the row itself carries
  defp current_version(vers, row, ref) do
    shown = ref["version"]
    cur = shown && Enum.find(vers, &(&1["version"] == shown))

    cur =
      cur || List.last(vers) ||
        (row && %{"version" => row["version"] || 1, "sha" => row["current_sha"], "body" => row["body"]})

    cur || %{"version" => shown || 1, "sha" => ref["sha"], "body" => nil}
  end

  defp field_diffs(pb, cb) do
    fields = for k <- ~w(model thinking title effort), pb[k] != cb[k], do: %{k: k, old: pb[k], new: cb[k]}
    fields = fields ++ settings_diff(pb, cb)
    po = Enum.map(pb["done_when"] || [], &to_string/1)
    pn = Enum.map(cb["done_when"] || [], &to_string/1)

    ad =
      if pb["access"] != cb["access"],
        do: plain_diff(pb["access"] || %{}, cb["access"] || %{}, family_of_body(cb)),
        else: []

    {fields, %{add: pn -- po, rm: po -- pn}, ad}
  end

  # the three settings changed between two versions (older versions carry only the legacy type: preset table)
  defp settings_diff(pb, cb) do
    sum = fn b -> if b["mode"] || b["settings"], do: Polianka.Settings.summary(Polianka.Settings.of_row(b)) end
    {o, n} = {sum.(pb), sum.(cb)}
    if o != n, do: [%{k: "settings", old: o, new: n}], else: []
  end

  defp family_of_body(b), do: if(b["mode"] || b["settings"], do: Polianka.Settings.family_of_row(b))

  defp non_empty([_ | _] = l), do: l
  defp non_empty(_), do: nil

  # design B: one "Changed since vN" line from the task/field/done/access delta; losses are bold
  defp summary(rows, fields, done, ad) do
    plus = Enum.count(rows, &(elem(&1, 0) == "+"))
    minus = Enum.count(rows, &(elem(&1, 0) == "-"))

    task =
      cond do
        plus > 0 and minus == 0 -> [%{text: "task adds #{plus} line#{if plus > 1, do: "s"}", strong: false}]
        plus + minus > 0 -> [%{text: "task edited (+#{plus} −#{minus} lines)", strong: false}]
        true -> []
      end

    f = for x <- fields, do: %{text: "#{x.k} #{x.old || "—"} → #{x.new || "—"}", strong: false}

    d =
      if(done.add != [], do: [%{text: "#{length(done.add)} new done-when", strong: false}], else: []) ++
        if done.rm != [], do: [%{text: "drops #{length(done.rm)} done-when", strong: true}], else: []

    a =
      Enum.flat_map(ad, fn
        %{add: add, rm: rm, k: k} ->
          w = if k == "Can change data", do: "data write", else: "write"

          if(rm != [], do: [%{text: "loses #{w} to #{Enum.join(rm, ", ")}", strong: true}], else: []) ++
            if add != [], do: [%{text: "gains #{w} to #{Enum.join(add, ", ")}", strong: false}], else: []

        %{k: "Notes"} ->
          [%{text: "notes edited", strong: false}]

        %{k: k, old: o, new: n} ->
          [
            %{
              text: if(o, do: "#{if k == "Can", do: "", else: "#{String.downcase(k)} "}#{n} (was #{o})", else: "#{n}"),
              strong: false
            }
          ]
      end)

    task ++ f ++ d ++ a
  end

  # access row label -> muted "was ..." note
  defp was_notes(ad) do
    Enum.reduce(ad, %{}, fn d, acc ->
      row =
        case d.k do
          "Can change data" -> "Data"
          k -> k
        end

      note =
        if Map.has_key?(d, :add) do
          [d.rm != [] && "was also #{Enum.join(d.rm, ", ")}", d.add != [] && "new: #{Enum.join(d.add, ", ")}"]
          |> Enum.filter(& &1)
          |> Enum.join(" · ")
        else
          if d.old, do: "was #{d.old}", else: "new"
        end

      Map.update(acc, row, note, &(&1 <> " · " <> note))
    end)
  end

  @doc "The task split into paragraphs, each marked with a note when the latest revision changed it."
  def task_parts(task, prop) do
    task = to_string(task)
    added = (prop && prop[:prev_version] && prop[:added]) || MapSet.new()
    paras = if String.contains?(task, "```"), do: [task], else: String.split(task, ~r/\n\s*\n/)

    for p <- paras, String.trim(p) != "" do
      ls = p |> String.split("\n") |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))
      hit = Enum.count(ls, &MapSet.member?(added, &1))

      note =
        cond do
          hit == 0 -> nil
          hit == length(ls) and not prop.removed? -> "new in v#{prop.version}"
          true -> "edited in v#{prop.version}"
        end

      %{md: p, note: note}
    end
  end

  defp changed_fields(prev, body) do
    for k <- ~w(task_md model thinking settings role access done_when title effort context),
        if(k == "settings", do: settings_changed?(prev, body), else: prev[k] != body[k]),
        do: if(k == "task_md", do: "task", else: k)
  end

  defp settings_changed?(prev, body), do: settings_diff(prev, body) != []

  @doc "Line diff `[{mark, line}]`, mark \"+\" | \"-\" | \" \" (difflib.ndiff equivalent at line level)."
  def line_diff(a, b) do
    List.myers_difference(lines(a), lines(b))
    |> Enum.flat_map(fn
      {:eq, l} -> Enum.map(l, &{" ", &1})
      {:del, l} -> Enum.map(l, &{"-", &1})
      {:ins, l} -> Enum.map(l, &{"+", &1})
    end)
  end

  defp lines(nil), do: []

  defp lines(s),
    do: s |> to_string() |> String.split(~r/\r?\n/) |> then(&if(List.last(&1) == "", do: Enum.drop(&1, -1), else: &1))

  # ---------------------------------------------------------------- plain access words (access.py)

  @doc "See `PoliankaWeb.Components.StartCard.PlainAccess.normalize/1`."
  def normalize(a), do: PlainAccess.normalize(a)

  @doc "See `PoliankaWeb.Components.StartCard.PlainAccess.friendly/2`."
  def friendly(path, cwd \\ nil), do: PlainAccess.friendly(path, cwd)

  @doc "See `PoliankaWeb.Components.StartCard.PlainAccess.groups/2`."
  def groups(paths, cwd \\ nil), do: PlainAccess.groups(paths, cwd)

  @doc "See `PoliankaWeb.Components.StartCard.PlainAccess.risks/2`."
  def risks(a, mode \\ nil), do: PlainAccess.risks(a, mode)

  @doc "The structured plain-language access (access.py plain)."
  def plain(a, mode \\ nil), do: PlainAccess.plain(a, mode)

  @doc "The access as plain lines (access.py parts)."
  def parts(a, mode \\ nil), do: PlainAccess.parts(a, mode)

  @doc "One plain line (access.py line)."
  def line(a, mode \\ nil), do: PlainAccess.line(a, mode)

  @doc "What changed between two accesses in plain words (access.py plain_diff)."
  def plain_diff(old, new, mode \\ nil), do: PlainAccess.plain_diff(old, new, mode)

  @doc "What `new` adds over `old` (access.py widens)."
  def widens(old, new), do: PlainAccess.widens(old, new)

  @doc "What an access request adds, in plain words (access.py added)."
  def added(card, mode \\ nil), do: PlainAccess.added(card, mode)

  # ---------------------------------------------------------------- json helpers

  @json_cols ~w(access options versions body evidence questions signals warning effective_access)
  defp decode_row(r) when is_map(r),
    do:
      Enum.reduce(@json_cols, r, fn k, acc -> if Map.has_key?(acc, k), do: Map.update!(acc, k, &jdec/1), else: acc end)
      |> fix_versions()

  defp fix_versions(%{"versions" => v} = r) when is_list(v),
    do: %{r | "versions" => Enum.map(v, &Map.update(&1, "body", nil, fn b -> jdec(b) end))}

  defp fix_versions(r), do: r

  defp jdec(v), do: PlainAccess.jdec(v)

  # ---------------------------------------------------------------- components

  attr :v, :map, required: true

  @doc "The popup body (the TS access card with the full proposal), actions included."
  def popup(assigns) do
    ~H"""
    <div class="sc-pop acc-card pcard" data-start-card={@v.id} data-node={@v.node} data-topic={@v.topic}
      data-answer={"/frag/start/#{@v.id}/answer"}>
      <div class="acc-head">
        <span class="acc-icon" aria-hidden="true">🔒</span>
        <a class="acc-name" href={@v.href}>{@v.name}</a>
        <span :if={@v.request? && @v.label} class={"chip k-#{@v.mode}"}>{@v.label}</span>
        <span :if={@v.prop} class="vchip" data-vchip title="a proposal is a versioned record, not a session: nothing exists until Start, and Start runs exactly this version">v{@v.prop.version}<span :if={@v.prop.changed_labels != []}> · changed: {Enum.join(@v.prop.changed_labels, ", ")}</span></span>
        <button type="button" class="sc-x" data-sc-close aria-label="Close" title="Close (Esc)">✕</button>
      </div>
      <.request_body :if={@v.request?} v={@v} />
      <.proposal_body :if={!@v.request?} v={@v} />
      <details :if={eff_lines(@v.eff)} class="pa-eff" phx-mounted={Phoenix.LiveView.JS.ignore_attributes(["open"])}><summary>Sandbox detail</summary><.eff ea={@v.eff} /></details>
      <div class="small muted sc-cwd">cwd: <span class="mono">{@v.cwd}</span></div>
      <div :if={@v.prop} class="small muted prop-note">Not a session yet: it joins the sidebar's sessions only on Start<span :if={@v.prop.n_versions > 1}> · {@v.prop.n_versions} versions</span>.</div>
      <div :if={@v.prop && @v.prop.revising} class="prop-busy" data-revising>{@v.prop.author_name} is revising…</div>
      <div :if={@v.status == "open"} class="sc-acts row">
        <button :for={o <- @v.options} type="button" class={"btn sc-#{o.id}#{if o.id in ~w(start allow), do: " primary"}"}
          data-sc-answer={o.id} data-sha={@v.prop && @v.prop.sha} title={o.consequence}
          disabled={o.id == "start" and @v.prop != nil and @v.prop.revising}>{o.label}</button>
        <span class="sc-msg small muted" data-sc-msg role="status"></span>
      </div>
      <div :if={@v.status != "open"} class="small muted sc-closed">This card is {@v.status}.</div>
    </div>
    """
  end

  attr :v, :map, required: true

  defp request_body(assigns) do
    ~H"""
    <div :if={@v.why} class="acc-why"><span class="acc-k">why</span> {@v.why}</div>
    <div :if={@v.task} class="acc-task">{@v.task}</div>
    <div :if={@v.adds != []} class="pa-h">Asks to also</div>
    <ul :if={@v.adds != []} class="acc-lines acc-adds"><li :for={l <- @v.adds}><span class="acc-plus">+</span> {l}</li></ul>
    <div :if={@v.now_line} class="acc-now small muted"><span class="acc-k">now</span> {@v.now_line}</div>
    <div :if={@v.access && @v.access.risks != []} class="pa-risks" data-pa-risks><span class="pa-warn">⚠</span> {Enum.map_join(@v.access.risks, " · ", & &1.text)}</div>
    <details :if={@v.access} class="pa-after" open phx-mounted={Phoenix.LiveView.JS.ignore_attributes(["open"])}><summary>Access if allowed</summary><.block p={@v.access} risks={false} /></details>
    """
  end

  attr :v, :map, required: true

  defp proposal_body(assigns) do
    ~H"""
    <div :if={@v.prop && @v.prop.prev_version && @v.prop.summary != []} class="pc-sum" data-pc-sum><b>Changed since v{@v.prop.prev_version}:</b> <span :for={{s, i} <- Enum.with_index(@v.prop.summary)}>{if i > 0, do: " · "}<b :if={s.strong}>{s.text}</b><span :if={!s.strong}>{s.text}</span></span></div>
    <section class="pc-what" data-pc-what>
      <div :if={@v.title} class="pc-title">{@v.title}</div>
      <div :if={@v.task} class="sc-task" data-sc-task>
        <div :for={p <- task_parts(@v.task, @v.prop)} class={"md#{if p.note, do: " pc-chg"}"}>{PoliankaWeb.SessionLive.Md.html(p.md)}<div :if={p.note} class="pc-was">{p.note}</div></div>
      </div>
      <div :if={@v.done_when != []} class="pa-h">Done when</div>
      <ul :if={@v.done_when != []} class="pa-check"><li :for={d <- @v.done_when} class={if @v.prop && d in @v.prop.done_diff.add, do: "pc-chg"}><span class="pa-box" aria-hidden="true">☐</span><span>{d}</span><span :if={@v.prop && d in @v.prop.done_diff.add} class="pc-was"> · new in v{@v.prop.version}</span></li></ul>
      <div class="pc-meta small muted" data-pc-meta>{@v.meta}</div>
    </section>
    <section class="pc-access" data-pc-access><div class="pa-h">Access</div><.block p={@v.access} was={(@v.prop && @v.prop.was) || %{}} /></section>
    <.proposal_diff v={@v} />
    """
  end

  attr :v, :map, required: true

  defp proposal_diff(assigns) do
    ~H"""
    <section :if={@v.prop && @v.prop.prev_version && (@v.prop.rows != [] || @v.prop.fields != [] || @v.prop.done_diff.add != [] || @v.prop.done_diff.rm != [] || @v.prop.access_diff != [])} class="pc-diff">
      <details class="pdiff" data-pdiff phx-mounted={Phoenix.LiveView.JS.ignore_attributes(["open"])}>
        <summary>Exact diff from v{@v.prop.prev_version}<span :if={@v.prop.stats.plus > 0 || @v.prop.stats.minus > 0}> · task +{@v.prop.stats.plus} −{@v.prop.stats.minus} lines</span></summary>
        <ul class="pdf-fields">
          <li :for={f <- @v.prop.fields}><span class="pa-k">{f.k}</span> <s class="muted">{f.old || "—"}</s> → <b>{f.new || "—"}</b></li>
          <li :if={@v.prop.done_diff.add != [] || @v.prop.done_diff.rm != []}><span class="pa-k">Done when</span><span :for={x <- @v.prop.done_diff.add} class="pa-add">+ {x}</span><span :for={x <- @v.prop.done_diff.rm} class="pa-rm">− {x}</span></li>
          <.diffrow :for={d <- @v.prop.access_diff} d={d} />
        </ul>
        <div :if={@v.prop.rows != []} class="pdf" aria-label="task diff"><div :for={{m, l} <- @v.prop.rows} class={if m == "+", do: "dp", else: "dm"}><span class="pm" aria-hidden="true">{m}</span>{l}</div></div>
      </details>
    </section>
    """
  end

  defp eff_lines(%{"lines" => %{} = l}), do: l
  defp eff_lines(_), do: nil

  attr :ea, :map, required: true

  defp eff(assigns) do
    assigns = assign(assigns, l: eff_lines(assigns.ea))

    ~H"""
    <div class="eff-groups">
      <div class="eff-group eff-writes"><div class="eff-h small">Writes <span class="muted">(set by {Polianka.Human.ui()} / the manager)</span></div>
        <ul :if={(@l["writes"] || []) != []} class="eff-lines"><li :for={x <- @l["writes"]}>{x}</li></ul>
        <div :if={(@l["writes"] || []) == []} class="small muted">nothing (read-only)</div></div>
      <div class="eff-group eff-always"><div class="eff-h small">Always <span class="muted">(session's own)</span></div>
        <ul class="eff-lines"><li :for={x <- @l["always"] || []}>{x}</li></ul></div>
    </div>
    """
  end

  attr :p, :map, required: true
  attr :risks, :boolean, default: true
  attr :was, :map, default: %{}

  @doc "Readable access block (_plain_access.html block)."
  def block(assigns) do
    p = assigns.p
    assigns = assign(assigns, mapped: Enum.any?(p.change ++ p.data, &(&1.label not in &1.paths)))

    ~H"""
    <div class="pa" data-plain-access>
      <div class={"pa-row#{if @was["Works in"], do: " pc-chg"}"}><span class="pa-k">Works in</span><span class="pa-v"><span class="mono">{@p.works_in}</span><span :if={@was["Works in"]} class="pc-was"> · {@was["Works in"]}</span></span></div>
      <div class={"pa-row#{if @was["Can change"], do: " pc-chg"}"}><span class="pa-k">Can change</span><span class="pa-v">
        <span :for={g <- @p.change} class={"pa-chip#{if g.risk != "", do: " risk"}"} title={Enum.join(g.paths, ", ")}><span :if={g.risk != ""} class="pa-warn" aria-label="unusual">⚠ </span>{g.label}</span>
        <span :if={@p.change == []} class="muted">nothing (read-only)</span><span :if={@was["Can change"]} class="pc-was"> · {@was["Can change"]}</span></span></div>
      <div :if={@p.data != [] || @was["Data"]} class={"pa-row#{if @was["Data"], do: " pc-chg"}"}><span class="pa-k">Data</span><span class="pa-v"><span :for={g <- @p.data} class="pa-chip" title={Enum.join(g.paths, ", ")}>{g.label}</span><span :if={@p.data == []} class="muted">none</span><span :if={@was["Data"]} class="pc-was"> · {@was["Data"]}</span></span></div>
      <div class={"pa-row#{if @was["Can"], do: " pc-chg"}"}><span class="pa-k">Can</span><span class="pa-v pa-can"><span :for={c <- @p.can} class={"pa-i#{if !c.on, do: " off"}#{if c.risk, do: " risk"}"}><span :if={c.risk} class="pa-warn" aria-label="unusual">⚠ </span>{c.text}</span><span :if={@was["Can"]} class="pc-was"> · {@was["Can"]}</span></span></div>
      <div :if={@p.notes} class={"pa-row#{if @was["Notes"], do: " pc-chg"}"}><span class="pa-k">Notes</span><span class="pa-v pa-notes">{@p.notes}</span><span :if={@was["Notes"]} class="pc-was"> · {@was["Notes"]}</span></div>
      <div :if={@risks && @p.risks != []} class="pa-risks" data-pa-risks><span class="pa-warn">⚠</span> <span :for={{r, i} <- Enum.with_index(@p.risks)}>{if i > 0, do: " · "}{r.text}<span :if={r[:paths]} class="mono muted"> ({Enum.join(r.paths, ", ")})</span></span></div>
      <details :if={@mapped} class="pa-raw" phx-mounted={Phoenix.LiveView.JS.ignore_attributes(["open"])}><summary>exact paths</summary><ul>
        <%= for g <- @p.change ++ @p.data, pth <- g.paths do %><li><code>{pth}</code><span :if={g.label != pth} class="muted"> {g.label}</span></li><% end %>
      </ul></details>
    </div>
    """
  end

  attr :d, :map, required: true

  defp diffrow(assigns) do
    ~H"""
    <li class={"pa-d#{if @d[:risk], do: " risk"}"}><span class="pa-k">{@d.k}</span>
      <%= if Map.has_key?(@d, :add) do %><span :for={x <- @d.add} class="pa-add">+ {x}</span> <span :for={x <- @d.rm} class="pa-rm">− {x}</span>
      <% else %><s :if={@d.old} class="muted">{@d.old}</s><span :if={@d.old}> → </span><b>{@d.new || "—"}</b><% end %>
    </li>
    """
  end
end
