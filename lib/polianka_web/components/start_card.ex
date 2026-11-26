defmodule PoliankaWeb.Components.StartCard do
  @moduledoc """
  The full Start / access-request card shown in a popup (port of the TS hub's `_access_card.html`,
  `_plain_access.html`, `_eff_access.html`, `access.py` plain wording and `proposals.py card_info`).

  Pure view model: `view/2` takes an ask row (an `irreversible_class: "access"` ask; `access.op` is
  "start" for a spawn approval or "request" for an access request) plus its proposal row, the
  session's effective access and names, and returns everything `popup/1` renders. `load/2` reads
  those rows through `PoliankaWeb.Read`.
  """
  alias Polianka.Access.Policy
  use Phoenix.Component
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
               {:ok, l} <- Read.table(tid, "proposals") do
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
    "mode" => "mode",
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
    mode = (fl && fl["mode"]) || ac["mode"]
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
      takeaway: a["takeaway"],
      title: if(fl && fl["title"] && fl["title"] != (ac["session_name"] || ""), do: fl["title"]),
      task: (fl && fl["task_md"]) || ac["task"],
      done_when: (fl && fl["done_when"]) || [],
      meta: meta(fl, ac, mode),
      cwd: ((fl && fl["access"]) || ac["proposed"] || %{})["cwd"] || ".",
      prop: pp,
      access:
        if(op == "request",
          do: ac["proposed"] && plain(ac["proposed"], mode),
          else: plain((fl && fl["access"]) || ac["proposed"] || %{}, mode)
        ),
      why: ac["why"],
      adds: if(op == "request", do: added(ac, mode), else: []),
      now_line: if(op == "request" and ac["current"], do: line(ac["current"], mode)),
      eff: opts[:effective_access] || ac["effective_access"],
      options:
        Enum.map(opts_l, fn o ->
          %{id: opt(o, "id"), label: opt(o, "label") || opt(o, "id"), consequence: opt(o, "consequence")}
        end)
    }
  end

  defp opt(o, k) when is_map(o), do: o[k]
  defp opt(o, "id") when is_binary(o), do: o
  defp opt(o, "label") when is_binary(o), do: o
  defp opt(_, _), do: nil

  defp meta(fl, ac, mode) do
    f = fn k -> (fl && fl[k]) || ac[k] end

    [
      mode || "session",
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
      added:
        rows
        |> Enum.filter(&(elem(&1, 0) == "+"))
        |> Enum.map(&String.trim(elem(&1, 1)))
        |> Enum.reject(&(&1 == ""))
        |> MapSet.new(),
      removed?: Enum.any?(rows, &(elem(&1, 0) == "-")),
      n_versions: length(vers),
      revising: Polianka.Projection.Proposals.revising?(row, DateTime.utc_now()),
      author_name: author_name || "the author",
      full: if(cb["task_md"] || cb["access"] || cb["done_when"], do: cb)
    }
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
    fields = for k <- ~w(model thinking mode title effort), pb[k] != cb[k], do: %{k: k, old: pb[k], new: cb[k]}
    po = Enum.map(pb["done_when"] || [], &to_string/1)
    pn = Enum.map(cb["done_when"] || [], &to_string/1)
    ad = if pb["access"] != cb["access"], do: plain_diff(pb["access"] || %{}, cb["access"] || %{}, cb["mode"]), else: []
    {fields, %{add: pn -- po, rm: po -- pn}, ad}
  end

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
    for k <- ~w(task_md model thinking mode role access done_when title effort context),
        prev[k] != body[k],
        do: if(k == "task_md", do: "task", else: k)
  end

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

  @root_globs ["**", "*", "./**", ".", "./"]
  @mode_default %{
    "research" => %{"network" => "on", "jobs" => false, "commit" => false},
    "ops" => %{"network" => "on", "jobs" => true, "commit" => false},
    "build" => %{"network" => "hub-only", "jobs" => false, "commit" => true},
    "studio" => %{"network" => "hub-only", "jobs" => false, "commit" => true}
  }
  @friendly [
    {~r{(^|/)hub/tests?/}, "hub tests"},
    {~r{(^|/)hub/}, "hub code"},
    {~r{(^|/)ext/tests?/}, "ext tests"},
    {~r{(^|/)ext/}, "ext code"},
    {~r{(^|/)e2e/}, "e2e tests"},
    {~r{(^|/)dev/reports/ux_decisions\.md$}, "the ux decision notes"},
    {~r{(^|/)dev/reports/}, "dev reports"},
    {~r{(^|/)dev/specs/}, "spec drafts"},
    {~r{(^|/)docs?/}, "docs"},
    {~r{(^|/)scripts/}, "scripts"},
    {~r{(^|/)protocol/}, "protocol schemas"},
    {~r{(^|/)tests?/}, "tests"}
  ]

  def normalize(a) do
    a = (jdec(a) || %{}) |> Enum.reject(fn {_, v} -> is_nil(v) end) |> Map.new()

    out =
      Map.merge(
        %{
          "read" => ["**"],
          "write" => [],
          "commit" => false,
          "network" => "off",
          "jobs" => false,
          "job_hosts" => [],
          "data_write" => [],
          "notes" => nil
        },
        a
      )

    out =
      Enum.reduce(~w(read write job_hosts data_write), out, fn k, acc ->
        v = acc[k]
        v = if is_binary(v), do: v |> String.replace(",", "\n") |> String.split("\n"), else: v || []
        Map.put(acc, k, v |> Enum.map(&String.trim(to_string(&1))) |> Enum.reject(&(&1 == "")) |> Enum.uniq())
      end)

    out =
      Enum.reduce(~w(commit jobs), out, fn k, acc ->
        v = acc[k]

        Map.put(
          acc,
          k,
          if(is_binary(v), do: String.downcase(String.trim(v)) in ~w(1 true on yes), else: v not in [nil, false, 0])
        )
      end)

    out = if Policy.level?(out["network"]), do: out, else: Map.put(out, "network", "off")
    notes = out["notes"] && String.trim(to_string(out["notes"]))
    Map.put(out, "notes", if(notes in [nil, ""], do: nil, else: notes))
  end

  def friendly(path, cwd \\ nil) do
    p = String.trim(to_string(path))
    c = String.trim(cwd || ".", "/")

    cond do
      p in @root_globs -> "the whole folder"
      p == "/tmp" or String.starts_with?(p, "/tmp/") -> "/tmp"
      String.starts_with?(p, "/") -> p
      c not in [".", ""] and String.trim_trailing(p, "/") in [c, c <> "/**"] -> "all of #{c}/"
      true -> Enum.find_value(@friendly, p, fn {rx, n} -> if Regex.match?(rx, p), do: n end)
    end
  end

  def groups(paths, cwd \\ nil) do
    paths
    |> Enum.reduce([], fn p, acc ->
      l = friendly(p, cwd)

      case List.keyfind(acc, l, 0) do
        nil -> acc ++ [{l, [p]}]
        {_, ps} -> List.keyreplace(acc, l, 0, {l, ps ++ [p]})
      end
    end)
    |> Enum.map(fn {l, ps} -> %{label: l, paths: ps} end)
  end

  defp tmp?(x), do: x == "/tmp" or String.starts_with?(x, "/tmp/")

  defp under?(p, cwd) do
    p = if String.starts_with?(p, "./"), do: String.trim_leading(p, "./"), else: p
    cwd == "." or p == cwd or String.starts_with?(p, String.trim_trailing(cwd, "/") <> "/")
  end

  # split into per-flag risk rules in step 16 (module split)
  # credo:disable-for-next-line
  def risks(a, mode \\ nil) do
    n = normalize(a)
    cwd = n["cwd"] || "."
    w = n["write"]
    root = Enum.filter(w, &(&1 in @root_globs))
    absw = Enum.filter(w, &(String.starts_with?(&1, "/") and not tmp?(&1)))

    outside =
      Enum.filter(
        w,
        &(&1 not in root and &1 not in absw and cwd != "." and not under?(&1, cwd) and not tmp?(&1) and
            not String.starts_with?(&1, "dev/specs/"))
      )

    out =
      [
        root != [] && %{k: "root", text: "can change everything in the folder", paths: root},
        absw != [] && %{k: "abs", text: "can change files outside the folder", paths: absw},
        outside != [] && %{k: "outside", text: "can change files outside #{cwd}/", paths: outside}
      ]
      |> Enum.filter(& &1)

    out =
      case @mode_default[mode || ""] do
        nil ->
          out

        t ->
          out ++
            Enum.filter(
              [
                Policy.wider?(n["network"], t["network"]) &&
                  %{
                    k: "network",
                    text: if(n["network"] == "on", do: "full network access", else: "loopback network access")
                  },
                (n["jobs"] and not t["jobs"]) && %{k: "jobs", text: "can run background jobs"},
                (n["commit"] and not t["commit"]) && %{k: "commit", text: "can commit"}
              ],
              & &1
            )
      end

    if n["data_write"] != [] and mode not in [nil, "ops"],
      do: out ++ [%{k: "data", text: "can change data outside the folder", paths: n["data_write"]}],
      else: out
  end

  defp net_text("off"), do: "network ✗"
  defp net_text("hub-only"), do: "network (loopback only)"
  defp net_text("on"), do: "network (full)"

  @doc "The structured plain-language access (access.py plain)."
  # one branch per kind of access in a single readable walk: split into per-kind builders in step 16 (the card rewrite)
  # credo:disable-for-next-line
  def plain(a, mode \\ nil) do
    n = normalize(a)
    cwd = n["cwd"] || "."
    rk = risks(n, mode)
    flag = MapSet.new(rk, & &1.k)
    kind = for r <- rk, r.k in ~w(outside abs root), p <- r[:paths] || [], into: %{}, do: {p, r.k}
    change = for g <- groups(n["write"], cwd), do: Map.put(g, :risk, Enum.find_value(g.paths, "", &kind[&1]))
    hosts = if n["job_hosts"] != [], do: " (#{Enum.join(n["job_hosts"], ", ")})", else: ""

    can = [
      %{k: "commit", on: n["commit"], text: if(n["commit"], do: "commit ✓", else: "commit ✗"), risk: "commit" in flag},
      %{k: "network", on: n["network"] != "off", text: net_text(n["network"]), risk: "network" in flag},
      %{
        k: "jobs",
        on: n["jobs"],
        text: if(n["jobs"], do: "background jobs ✓" <> hosts, else: "background jobs ✗"),
        risk: "jobs" in flag
      }
    ]

    %{
      works_in: if(cwd != ".", do: "#{cwd}/", else: "the folder root"),
      cwd: cwd,
      change: change,
      read_only: n["write"] == [],
      data: Enum.map(groups(n["data_write"], cwd), &Map.put(&1, :risk, "")),
      can: can,
      notes: n["notes"],
      risks: rk
    }
  end

  defp labels(gs, n \\ 4) do
    ls = Enum.map(gs, & &1.label)
    n = if length(ls) <= n + 1, do: length(ls), else: n
    Enum.join(Enum.take(ls, n), ", ") <> if(length(ls) > n, do: " +#{length(ls) - n} more", else: "")
  end

  @doc "The access as plain lines (access.py parts)."
  def parts(a, mode \\ nil) do
    p = plain(a, mode)

    [
      "Works in: #{p.works_in}",
      "Can change: " <> if(p.change != [], do: labels(p.change, 99), else: "nothing (read-only)"),
      p.data != [] && "Can change data: " <> labels(p.data, 99),
      "Can: " <> Enum.map_join(p.can, " · ", & &1.text),
      p.notes && "Notes: " <> p.notes,
      p.risks != [] && "Heads-up: " <> Enum.map_join(p.risks, "; ", & &1.text)
    ]
    |> Enum.filter(& &1)
  end

  @doc "One plain line (access.py line)."
  def line(a, mode \\ nil)
  def line(a, _) when a in [nil, %{}], do: ""

  # one pass over the plain parts in the order the card shows them: split with plain/2 in step 16
  # credo:disable-for-next-line
  def line(a, mode) do
    p = plain(a, mode)
    safe = Enum.filter(p.change, &(&1.risk == ""))

    out =
      [
        p.cwd != "." && "in #{p.works_in}",
        cond do
          safe != [] -> "changes " <> labels(safe)
          p.change == [] -> "read-only"
          true -> nil
        end
      ] ++
        Enum.flat_map(
          [{"root", "⚠ changes "}, {"outside", "⚠ outside #{p.works_in}: "}, {"abs", "⚠ outside the folder: "}],
          fn {k, pre} ->
            case Enum.filter(p.change, &(&1.risk == k)) do
              [] -> []
              bad -> [pre <> labels(bad)]
            end
          end
        )

    out = Enum.filter(out, &(&1 not in [nil, false, ""]))
    out = if p.data != [], do: out ++ ["data: " <> labels(p.data, 2)], else: out
    Enum.join(out ++ can_parts(p.can), " · ")
  end

  defp can_parts(can) do
    for c <- can, c.on do
      t =
        case c.k do
          "commit" -> "commits"
          "network" -> if String.contains?(c.text, "loopback"), do: "loopback network", else: "full network"
          "jobs" -> String.replace(c.text, " ✓", "")
        end

      if(c.risk, do: "⚠ ", else: "") <> t
    end
  end

  @doc "What changed between two accesses in plain words (access.py plain_diff)."
  def plain_diff(old, new, mode \\ nil) do
    o = plain(old, mode)
    n = plain(new, mode)
    out = if o.cwd != n.cwd, do: [%{k: "Works in", old: o.works_in, new: n.works_in, risk: false}], else: []

    out =
      out ++
        Enum.flat_map([{"Can change", :change}, {"Can change data", :data}], fn {k, key} ->
          ol = Enum.map(Map.fetch!(o, key), & &1.label)
          nl = Enum.map(Map.fetch!(n, key), & &1.label)
          add = nl -- ol
          rm = ol -- nl

          if add != [] or rm != [],
            do: [
              %{
                k: k,
                add: add,
                rm: rm,
                risk: key == :change and Enum.any?(n.change, &(&1.label in add and &1.risk != ""))
              }
            ],
            else: []
        end)

    oc = Map.new(o.can, &{&1.k, &1})

    out =
      out ++
        Enum.flat_map(n.can, fn c ->
          b = oc[c.k]
          if b == nil or b.text != c.text, do: [%{k: "Can", old: b && b.text, new: c.text, risk: c.risk}], else: []
        end)

    if o.notes != n.notes, do: out ++ [%{k: "Notes", old: o.notes, new: n.notes, risk: false}], else: out
  end

  defp covered?(path, roots) do
    p = String.trim_trailing(path, "/")

    Enum.any?(roots, fn r ->
      r2 = String.trim_trailing(r, "/")
      base = if String.ends_with?(r2, "/**"), do: String.slice(r2, 0..-4//1)

      p == r2 or glob?(p, r2) or glob?(p <> "/x", r2) or
        (base != nil and (p == base or String.starts_with?(p, base <> "/"))) or
        (not String.contains?(r2, ["*", "?", "["]) and String.starts_with?(p, r2 <> "/"))
    end)
  end

  # fnmatchcase: `*` matches anything (including "/")
  defp glob?(s, pat) do
    rx = pat |> Regex.escape() |> String.replace("\\*", ".*") |> String.replace("\\?", ".")
    Regex.match?(~r/\A#{rx}\z/s, s)
  end

  @doc "What `new` adds over `old` (access.py widens)."
  def widens(old, new) do
    o = normalize(old)
    n = normalize(new)

    out =
      Enum.flat_map([{"write", "writes"}, {"data_write", "data"}], fn {k, l} ->
        case Enum.reject(n[k], &covered?(&1, o[k])) do
          [] -> []
          extra -> ["#{l}: #{Enum.join(extra, ", ")}"]
        end
      end)

    hosts = n["job_hosts"] -- o["job_hosts"]

    out ++
      Enum.filter(
        [
          (n["commit"] and not o["commit"]) && "commits",
          Policy.wider?(n["network"], o["network"]) && "network: #{n["network"]}",
          (n["jobs"] and not o["jobs"]) && "jobs: on",
          hosts != [] && "job hosts: #{Enum.join(hosts, ", ")}"
        ],
        & &1
      )
  end

  defp add_line(add) do
    a = add || %{}

    Enum.filter(
      [
        a["write"] not in [nil, []] && "change " <> labels(groups(List.wrap(a["write"])), 99),
        a["commit"] && "commit ✓",
        a["network"] in ["hub-only", "on"] && net_text(a["network"]),
        a["jobs"] && "background jobs ✓",
        a["job_hosts"] not in [nil, []] && "job hosts: #{Enum.join(a["job_hosts"], ", ")}",
        a["data_write"] not in [nil, []] && "change data: " <> labels(groups(List.wrap(a["data_write"])), 99)
      ],
      &(&1 not in [nil, false])
    )
  end

  @doc "What an access request adds, in plain words (access.py added)."
  def added(card, mode \\ nil) do
    c = card || %{}
    m = mode || c["mode"]

    out =
      if c["proposed"] && c["current"] != nil do
        plain_diff(c["current"], c["proposed"], m)
        |> Enum.map(fn d ->
          cond do
            d.k in ["Can change", "Can change data"] and d[:add] not in [nil, []] ->
              if(d.k == "Can change", do: "change ", else: "change data: ") <> Enum.join(d.add, ", ")

            d.k == "Can" and is_binary(d.new) and not String.contains?(d.new, "✗") and
                (d.old == nil or String.contains?(d.old, "✗") or String.contains?(d.old, "loopback")) ->
              d.new

            true ->
              nil
          end
        end)
        |> Enum.filter(& &1)
      end

    if out not in [nil, []] and widens(c["current"], c["proposed"]) != [], do: out, else: add_line(c["add"])
  end

  # ---------------------------------------------------------------- json helpers

  @json_cols ~w(access options versions body evidence questions signals warning effective_access)
  defp decode_row(r) when is_map(r),
    do:
      Enum.reduce(@json_cols, r, fn k, acc -> if Map.has_key?(acc, k), do: Map.update!(acc, k, &jdec/1), else: acc end)
      |> fix_versions()

  defp fix_versions(%{"versions" => v} = r) when is_list(v),
    do: %{r | "versions" => Enum.map(v, &Map.update(&1, "body", nil, fn b -> jdec(b) end))}

  defp fix_versions(r), do: r

  defp jdec(s) when is_binary(s) do
    case JSON.decode(s) do
      {:ok, v} -> v
      _ -> nil
    end
  end

  defp jdec(v), do: v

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
        <span :if={@v.request? && @v.mode} class={"chip k-#{@v.mode}"}>{@v.mode}</span>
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
      <div class="eff-group eff-writes"><div class="eff-h small">Writes <span class="muted">(set by Lili / the manager)</span></div>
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
