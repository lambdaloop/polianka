defmodule PoliankaWeb.SessionLive.ToolSummary do
  @moduledoc """
  Tool summary row of the chat (the `livemd.tool_view` key): the one-line summary of a tool call's
  args (`tool_key/3`) and the short outcome of a finished call (`tool_outcome/3`, `test_outcome/1`).
  `PoliankaWeb.SessionLive.Notes` delegates to these.
  """

  @key_order ~w(command path file_path takeaway name title pattern query url id claim)
  @md_keys ~w(text task message body note done_when prompt details summary description)

  @doc "One-line summary of a tool call's args (the summary row's `.targs`)."
  def tool_key(name, args, summary) do
    name = name || "tool"
    args = Polianka.ContextRef.strip_deep(args)
    key = if is_map(args), do: args_key(name, args)
    short(Polianka.ContextRef.strip(key || summary || ""))
  end

  defp args_key(name, a) do
    cond do
      # jcode tools carry an `intent` argument: the row reads as what the step is for (spec 2.2)
      is_binary(a["intent"]) and String.trim(a["intent"]) != "" ->
        first_line(a["intent"])

      name == "bash" or (is_binary(a["command"]) and name != "hub_watch") ->
        if is_binary(a["command"]), do: "$ " <> first_line(a["command"])

      name in ["ipython", "python"] and is_binary(a["code"]) ->
        code_key(a["code"])

      name in ~w(read write edit ls grep find) or (is_binary(a["path"]) and name != "hub_spec") ->
        path_key(name, a)

      name in ["contact_parent", "hub_send"] and is_binary(a["message"] || a["text"]) ->
        send_key(name, a)

      String.starts_with?(name, "hub_") and is_binary(a["takeaway"]) ->
        a["takeaway"]

      true ->
        generic_key(a)
    end
  end

  defp code_key(code) do
    real = code |> String.split("\n") |> Enum.reject(&(String.trim(&1) == ""))
    first = first_line(code)

    if String.starts_with?(first, "%%") do
      rest = real |> Enum.drop(1) |> List.first("") |> String.trim()
      if(String.starts_with?(first, "%%bash"), do: "$ ", else: first <> " ") <> rest
    else
      first
    end
  end

  defp path_key(name, a) do
    path = a["path"] || a["file_path"]

    if is_binary(path) do
      k = tail(path)

      k =
        if name == "read" and (is_integer(a["offset"]) or is_integer(a["limit"])) do
          off = if is_integer(a["offset"]), do: a["offset"], else: 1
          k <> ":#{off}" <> if(is_integer(a["limit"]), do: "–#{off + a["limit"] - 1}", else: "")
        else
          k
        end

      if is_binary(a["pattern"]), do: k <> " " <> a["pattern"], else: k
    end
  end

  defp send_key(name, a) do
    msg = a["message"] || a["text"]
    to = if name == "hub_send", do: a["to"], else: "parent"
    why = if name == "contact_parent", do: a["reason"], else: a["as"]

    if(to, do: "→ #{to}", else: "") <>
      if(why && why != "follow_up", do: " (#{why})", else: "") <>
      if(to, do: ": ", else: "") <> first_line(msg)
  end

  defp generic_key(a) do
    cond do
      k = Enum.find(@key_order, &(is_binary(a[&1]) and String.trim(a[&1]) != "")) ->
        first_line(a[k])

      k =
          Enum.find(
            ~w(queries urls files paths),
            &(is_list(a[&1]) and a[&1] != [] and Enum.all?(a[&1], fn x -> is_binary(x) end))
          ) ->
        v = a[k]
        hd(v) <> if(length(v) > 1, do: "  (+#{length(v) - 1})", else: "")

      true ->
        strs =
          (Enum.filter(
             @md_keys ++ ~w(question questions query queries),
             &(is_binary(a[&1]) and String.trim(a[&1]) != "")
           )
           |> Enum.map(&a[&1])) ++
            (a |> Map.values() |> Enum.filter(&(is_binary(&1) and String.trim(&1) != "")))

        case strs do
          [s | _] -> first_line(s)
          [] -> a |> Enum.take(3) |> Enum.map_join(", ", fn {k, v} -> "#{k}: #{chip_val(v)}" end)
        end
    end
  end

  defp chip_val(v) when is_binary(v), do: v
  defp chip_val(v), do: JSON.encode!(v)

  defp first_line(s) do
    s |> String.split("\n") |> Enum.find("", &(String.trim(&1) != "")) |> String.trim()
  end

  @doc false
  def tail(p) do
    parts = String.split(p, "/", trim: true)
    if length(parts) > 3, do: "…/" <> Enum.join(Enum.take(parts, -3), "/"), else: p
  end

  @doc false
  def short(s, n \\ 200) do
    s = to_string(s)
    if String.length(s) <= n, do: s, else: String.slice(s, 0, n - 1) <> "…"
  end

  @doc """
  One short outcome for a finished tool row, from fixed parsers only (no model, spec 2.6):
  test runs ("9 passed", "2 failed: a, b"), bsub ("job 1 on q"), git commit ("4fceced, 3 files +210/−4"),
  hub tools (their own one-line text). A failure gives its last error line verbatim, prefixed "✕ ".
  Clipped at 80 cells with "…". Unknown output gives nil.
  """
  def tool_outcome(name, out, err?) do
    t = to_string(out || "")

    o =
      cond do
        t == "" ->
          nil

        r = tests_outcome(t) ->
          r

        r = traceback_line(t) ->
          r

        err? ->
          err_line(t)

        r = bsub_outcome(t) ->
          r

        r = git_outcome(t) ->
          r

        String.starts_with?(to_string(name), "hub_") or name in ["contact_parent", "report_update", "ledger_append"] ->
          hub_outcome(t)

        true ->
          nil
      end

    o && clip80(o)
  end

  defp clip80(s) do
    s = s |> String.split() |> Enum.join(" ")
    if String.length(s) <= 80, do: s, else: (String.slice(s, 0, 79) |> String.replace(~r/\s+\S*$/u, "")) <> "…"
  end

  defp lines(t), do: t |> String.split("\n") |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == "" or &1 =~ ~r/^`{3}/))

  defp err_line(t) do
    ls = lines(t)

    l =
      Enum.find(Enum.reverse(ls), &Regex.match?(~r/(Error|Exception|error:|failed|FAILED|fatal:)/, &1)) || List.last(ls)

    l && "✕ " <> l
  end

  defp traceback_line(t) do
    if String.contains?(t, "Traceback (most recent call last)") do
      l = t |> lines() |> Enum.reverse() |> Enum.find(&Regex.match?(~r/^[\w.]+(Error|Exception|Interrupt|Exit)\b/, &1))
      l && "✕ " <> l
    end
  end

  @doc "The pass/fail summary of a test run's output (pytest, cargo, ExUnit), or nil."
  def test_outcome(t) when is_binary(t), do: tests_outcome(t)
  def test_outcome(_), do: nil

  defp tests_outcome(t) do
    failed = Regex.scan(~r/^(?:FAILED|ERROR)\s+\S+?::(\S+)/m, t) |> Enum.map(&List.last/1) |> Enum.uniq()

    cond do
      # pytest summary: "==== 2 failed, 9 passed in 1.2s ===="
      m = Regex.run(~r/=+ (.*?\b(?:passed|failed|error)s?\b.*?) in [\d.]+s/, t) ->
        nf = cnt(m, ~r/(\d+) failed/) + cnt(m, ~r/(\d+) errors?/)
        np = cnt(m, ~r/(\d+) passed/)
        fail_or_pass(nf, np, failed)

      # cargo: "test result: FAILED. 7 passed; 2 failed;"
      ms = Regex.scan(~r/test result: \w+\. (\d+) passed; (\d+) failed/, t) |> nonempty() ->
        np = ms |> Enum.map(&String.to_integer(Enum.at(&1, 1))) |> Enum.sum()
        nf = ms |> Enum.map(&String.to_integer(Enum.at(&1, 2))) |> Enum.sum()
        cf = Regex.scan(~r/^test (\S+) \.\.\. FAILED/m, t) |> Enum.map(&List.last/1)
        fail_or_pass(nf, np, cf)

      # ExUnit: "31 tests, 2 failures" or the hub's "Result: 30/31 passed"
      m = Regex.run(~r/(\d+) tests?, (\d+) failures?/, t) ->
        [_, n, f] = m
        fail_or_pass(String.to_integer(f), String.to_integer(n) - String.to_integer(f), exunit_failed(t))

      m = Regex.run(~r/Result: (\d+)\/(\d+) passed/, t) ->
        [_, p, n] = m
        fail_or_pass(String.to_integer(n) - String.to_integer(p), String.to_integer(p), exunit_failed(t))

      m = Regex.run(~r/Result: (\d+) passed/, t) ->
        "#{Enum.at(m, 1)} passed"

      true ->
        nil
    end
  end

  defp nonempty([]), do: nil
  defp nonempty(l), do: l

  defp cnt(m, re),
    do:
      (case Regex.run(re, hd(m)) do
         [_, n] -> String.to_integer(n)
         _ -> 0
       end)

  defp exunit_failed(t), do: Regex.scan(~r/^\s*\d+\) test (.+?) \(/m, t) |> Enum.map(&List.last/1)

  defp fail_or_pass(0, np, _), do: "#{np} passed"
  defp fail_or_pass(nf, _np, []), do: "#{nf} failed"
  defp fail_or_pass(nf, _np, names), do: "#{nf} failed: " <> Enum.join(names, ", ")

  defp bsub_outcome(t) do
    case Regex.run(~r/Job <(\d+)> is submitted to (?:default )?queue <([^>]+)>/, t) do
      [_, id, q] -> "job #{id} on #{q}"
      _ -> nil
    end
  end

  defp git_outcome(t) do
    with [_, sha] <- Regex.run(~r/^\[[^\]\s]+(?: \(root-commit\))? ([0-9a-f]{7,})\]/m, t) do
      st = Regex.run(~r/(\d+) files? changed(?:, (\d+) insertions?\(\+\))?(?:, (\d+) deletions?\(-\))?/, t)

      case st do
        [_, f | rest] ->
          [i, d] = (rest ++ ["0", "0"]) |> Enum.take(2) |> Enum.map(&if(&1 == "", do: "0", else: &1))
          "#{sha}, #{f} file#{if f == "1", do: "", else: "s"} +#{i}/−#{d}"

        _ ->
          sha
      end
    else
      _ -> nil
    end
  end

  defp hub_outcome(t) do
    s =
      case JSON.decode(String.trim(t)) do
        {:ok, %{"text" => x}} when is_binary(x) -> x
        {:ok, _} -> nil
        _ -> t
      end

    s && s |> lines() |> List.first()
  end
end
