defmodule PoliankaWeb.Components.StartCard.PlainAccess do
  @moduledoc """
  The plain-language wording of an access (port of the TS hub's `access.py`): normalising an access,
  its risks, readable groups and lines, the diff between two accesses and what an access request adds.
  `PoliankaWeb.Components.StartCard` delegates its public access functions here.
  """
  alias Polianka.Access.Policy

  @doc false
  def jdec(s) when is_binary(s) do
    case JSON.decode(s) do
      {:ok, v} -> v
      _ -> nil
    end
  end

  def jdec(v), do: v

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
  def risks(a, mode \\ nil) do
    n = normalize(a)
    cwd = n["cwd"] || "."
    w = n["write"]
    root = Enum.filter(w, &(&1 in @root_globs))
    absw = Enum.filter(w, &(String.starts_with?(&1, "/") and not tmp?(&1)))
    outside = outside_writes(w, root, absw, cwd)

    out =
      [
        root != [] && %{k: "root", text: "can change everything in the folder", paths: root},
        absw != [] && %{k: "abs", text: "can change files outside the folder", paths: absw},
        outside != [] && %{k: "outside", text: "can change files outside #{cwd}/", paths: outside}
      ]
      |> Enum.filter(& &1)

    out ++ mode_risks(n, mode) ++ data_risks(n, mode)
  end

  defp outside_writes(w, root, absw, cwd) do
    Enum.filter(
      w,
      &(&1 not in root and &1 not in absw and cwd != "." and not under?(&1, cwd) and not tmp?(&1) and
          not String.starts_with?(&1, "dev/specs/"))
    )
  end

  # what the access widens beyond the mode's defaults (network, jobs, commit)
  defp mode_risks(n, mode) do
    case @mode_default[mode || ""] do
      nil ->
        []

      t ->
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
  end

  defp data_risks(n, mode) do
    if n["data_write"] != [] and mode not in [nil, "ops"],
      do: [%{k: "data", text: "can change data outside the folder", paths: n["data_write"]}],
      else: []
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
end
