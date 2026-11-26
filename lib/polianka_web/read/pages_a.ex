defmodule PoliankaWeb.Read.PagesA do
  @moduledoc """
  Reads for the hub pages lane A (rows 17, 19, 20, 25): build, policies/access, audit, sandbox.
  Port of the hub's `build.py` queries (gates, worktrees, suggestions), `routes.py _audit_rows` and the
  policies / sandbox views. Every loader goes through `PoliankaWeb.HomeLive.Pages.read(:table, ...)` (bounded,
  fakeable in tests); the shaping functions are pure over projection rows.
  """
  alias PoliankaWeb.HomeLive.Pages

  @open_gate_states ~w(drafting submitted)

  # ------------------------------------------------------------------ loaders

  @doc "Build page data for a topic: gates, worktrees, suggestions (row 17)."
  def build(tid) do
    with {:ok, gates} <- tbl(tid, "build_gates"),
         {:ok, wts} <- tbl(tid, "worktrees"),
         {:ok, props} <- tbl(tid, "proposals"),
         {:ok, ss} <- tbl(tid, "sessions") do
      {:ok, build_view(gates, wts, props, names(ss))}
    end
  end

  @doc "Audit rows for a topic, newest first (row 20)."
  def audit(tid) do
    with {:ok, rows} <- tbl(tid, "audit_rows"),
         {:ok, ss} <- tbl(tid, "sessions"),
         do: {:ok, audit_view(rows, names(ss))}
  end

  @doc "Policies (ledger policy entries), open grants and each session's access (row 19)."
  def policies(tid) do
    with {:ok, led} <- tbl(tid, "ledger_entries"),
         {:ok, grants} <- tbl(tid, "grants"),
         {:ok, ss} <- tbl(tid, "sessions"),
         do: {:ok, policies_view(led, grants, ss)}
  end

  @doc "Sessions with their sandbox state (row 25)."
  def sandbox(tid) do
    with {:ok, ss} <- tbl(tid, "sessions"), do: {:ok, sandbox_view(ss)}
  end

  defp tbl(tid, t) do
    case Pages.read(:table, [tid, t]) do
      {:ok, l} when is_list(l) -> {:ok, Enum.filter(l, &(row_topic(&1) in [nil, tid]))}
      {:ok, _} -> {:ok, []}
      err -> err
    end
  end

  defp row_topic(r), do: PoliankaWeb.Components.Data.g(r, :topic)

  # ------------------------------------------------------------------ shaping (pure)

  @doc "Shape build rows like build.py: gates (open first), live/removed worktrees, open/resolved suggestions."
  def build_view(gates, wts, props, names \\ %{}) do
    gates =
      gates
      |> Enum.map(&gate/1)
      |> Enum.map(&Map.put(&1, "node_name", names[&1["node"]]))
      |> Enum.sort_by(&to_string(&1["updated_at"]), :desc)

    wts =
      wts
      |> Enum.map(&strmap/1)
      |> Enum.map(&Map.put(&1, "node_name", names[&1["node"]]))
      |> Enum.sort_by(&to_string(&1["name"]))

    {removed, live} = Enum.split_with(wts, &(&1["state"] == "removed"))

    sug =
      props
      |> Enum.map(&strmap/1)
      |> Enum.filter(&(&1["kind"] in ~w(build_suggestion graduate)))
      |> Enum.map(&(&1 |> Map.put("body", dec(&1["body"]) || %{}) |> Map.put("node_name", names[&1["node"]])))
      |> Enum.sort_by(&{to_int(&1["event_rowid"]), to_string(&1["created_at"])}, :desc)

    {open_sg, done_sg} = Enum.split_with(sug, &(&1["state"] == "open"))

    %{
      gates: gates,
      open_gates: Enum.filter(gates, & &1["open"]),
      closed_gates: Enum.reject(gates, & &1["open"]),
      worktrees: live,
      removed_worktrees: removed,
      suggestions: open_sg,
      resolved_suggestions: done_sg
    }
  end

  @doc "One gate (build.gate_dict): decoded history, rebounds, open flag."
  def gate(r) do
    r = strmap(r)
    h = List.wrap(dec(r["history"]) || [])

    r
    |> Map.put("history", h)
    |> Map.put("rebounds", Enum.filter(h, &(is_map(&1) and &1["op"] == "spec_rebound")))
    |> Map.put("open", r["state"] in @open_gate_states or r["last_op"] == "deviation")
  end

  @doc "Audit rows newest first with decoded why/undo and node names."
  def audit_view(rows, names \\ %{}) do
    rows
    |> Enum.map(&strmap/1)
    |> Enum.map(
      &(&1
        |> Map.put("why", dec(&1["why"]) || &1["why"])
        |> Map.put("undo", dec(&1["undo"]))
        |> Map.put("node_name", names[&1["node"]]))
    )
    |> Enum.sort_by(&to_int(&1["event_rowid"]), :desc)
  end

  @doc "Undo button label for an audit row (audit.html)."
  def undo_label(%{"op" => "revert_commit", "args" => a}), do: "Undo (revert #{short(a["sha"])})"
  def undo_label(_), do: "Undo"

  @doc "Charter policies (active/proposed policy entries), open grants, session access rows."
  def policies_view(led, grants, ss) do
    pol =
      led
      |> Enum.map(&strmap/1)
      |> Enum.filter(&(&1["type"] == "policy" and (&1["status"] || "active") in ~w(active proposed expired)))
      |> Enum.map(&Map.put(&1, "fields", dec(&1["fields"]) || %{}))
      |> Enum.reject(&(&1["fields"]["role"] == "grant" or &1["role"] == "grant"))
      |> Enum.sort_by(&to_string(&1["ts"]), :desc)

    gr =
      grants
      |> Enum.map(&strmap/1)
      |> Enum.filter(&(&1["state"] == "open"))
      |> Enum.sort_by(&to_string(&1["created_at"]), :desc)

    %{policies: pol, grants: gr, sessions: sandbox_view(ss)}
  end

  @doc "Policy effect word: fields.effect, else the text prefix (NEVER/DENY/ASK/WRITE/ALLOW)."
  def effect(p) do
    f = p["fields"] || %{}

    cond do
      is_binary(f["effect"]) -> String.upcase(f["effect"])
      m = Regex.run(~r/^\s*(NEVER|DENY|ASK|WRITE|ALLOW)\b/i, to_string(p["text"])) -> String.upcase(Enum.at(m, 1))
      true -> "POLICY"
    end
  end

  @doc "Sessions with sandbox, sandbox_state, access summary; manager first, then by name."
  def sandbox_view(ss) do
    ss
    |> Enum.map(&strmap/1)
    |> Enum.reject(&(&1["status"] in ~w(archived)))
    |> Enum.map(fn s ->
      acc = dec(s["effective_access"]) || dec(s["access"]) || %{}

      s
      |> Map.put("sandbox", dec(s["sandbox"]))
      |> Map.put("sandbox_state", s["sandbox_state"] || get_in_map(dec(s["sandbox"]), "state") || "off")
      |> Map.put("access_text", access_text(acc, dec(s["write_roots"])))
      |> Map.put("root?", s["is_root"] in [true, 1])
    end)
    |> Enum.sort_by(&{not &1["root?"], to_string(&1["name"])})
  end

  @doc "One-line access summary: writes, network, mode."
  def access_text(acc, roots \\ nil) do
    acc = if is_map(acc), do: acc, else: %{}
    w = acc["writes"] || acc["write"] || acc["paths"] || roots
    w = w |> List.wrap() |> Enum.map(&to_string/1) |> Enum.reject(&(&1 == ""))

    parts = [
      if(w == [], do: "read-only", else: "writes " <> Enum.join(w, ", ")),
      if(net = acc["network"] || acc["net"], do: "net #{fmt(net)}"),
      if(m = acc["mode"], do: "mode #{m}")
    ]

    parts |> Enum.reject(&is_nil/1) |> Enum.join(" · ")
  end

  def short(nil), do: ""
  def short(s), do: String.slice(to_string(s), 0, 8)

  defp fmt(v) when is_binary(v), do: v
  defp fmt(v) when is_list(v), do: Enum.join(Enum.map(v, &to_string/1), ", ")
  defp fmt(v), do: inspect(v)

  defp get_in_map(%{} = m, k), do: m[k]
  defp get_in_map(_, _), do: nil

  defp names(ss), do: Map.new(ss, &{PoliankaWeb.Components.Data.g(&1, :id), PoliankaWeb.Components.Data.g(&1, :name)})

  defp strmap(%{} = m), do: Map.new(m, fn {k, v} -> {to_string(k), v} end)

  defp dec(v) when is_binary(v),
    do:
      (case JSON.decode(v) do
         {:ok, x} -> x
         _ -> nil
       end)

  defp dec(v), do: v

  defp to_int(v) when is_integer(v), do: v

  defp to_int(v) when is_binary(v),
    do:
      (case Integer.parse(v) do
         {n, _} -> n
         _ -> 0
       end)

  defp to_int(_), do: 0
end
