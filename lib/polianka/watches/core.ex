defmodule Polianka.Watches.Core do
  @moduledoc """
  Pure rules of a watch, ported from ext/src/watch/watches.ts (04 §2–§3): spec normalisation, conditions,
  side-effect classification, progress + ETA, digests and wake texts. No processes, no clock: `now` is in ms.
  """

  alias Polianka.Watches.Templates

  @type result :: %{
          exit: integer() | nil,
          stdout: String.t(),
          stderr: String.t(),
          ms: non_neg_integer(),
          error: boolean()
        }

  @default_infra ~r/NODE_FAIL|node[ _-]fail(?:ure)?|\bPREEMPT(?:ED|ION)?\b|requeued|Connection (?:refused|reset by peer|timed out)|ssh: connect to host|Could not resolve host|No route to host|Host is unreachable|Temporary failure in name resolution|slurmstepd: error: \*\*\* .*(?:NODE|PREEMPT)/i
  def default_infra_re, do: @default_infra

  # ------------------------------------------------------------------ small helpers

  def truncate(nil, _), do: ""

  def truncate(s, n) do
    s = to_string(s)
    if String.length(s) <= n, do: s, else: String.slice(s, 0, max(n - 1, 0)) <> "…"
  end

  def iso(ms), do: ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()

  def parse_iso(nil), do: nil

  def parse_iso(s) when is_binary(s) do
    case DateTime.from_iso8601(s) do
      {:ok, dt, _} -> DateTime.to_unix(dt, :millisecond)
      _ -> nil
    end
  end

  def parse_iso(n) when is_number(n), do: trunc(n)

  @doc "Seconds. Numbers pass through; strings like `90`, `5m`, `1.5h`, `200ms`."
  def parse_duration(v, dflt) when v in [nil, ""], do: dflt
  def parse_duration(v, _) when is_number(v), do: v

  def parse_duration(v, _) do
    case Regex.run(~r/^\s*(\d+(?:\.\d+)?)\s*(ms|s|m|h|d)?\s*$/, to_string(v)) do
      nil ->
        raise ArgumentError, "bad duration #{v}"

      [_, n | rest] ->
        {n, _} = Float.parse(n)
        n = if n == trunc(n), do: trunc(n), else: n

        case List.first(rest) || "s" do
          "ms" -> n / 1000
          "s" -> n
          "" -> n
          "m" -> n * 60
          "h" -> n * 3600
          "d" -> n * 86400
        end
    end
  end

  def fmt_dur(sec) do
    sec = max(0, round(sec))
    h = div(sec, 3600)
    m = div(rem(sec, 3600), 60)

    cond do
      h > 0 -> "#{h}h#{String.pad_leading(Integer.to_string(m), 2, "0")}m"
      m > 0 -> "#{m}m"
      true -> "#{sec}s"
    end
  end

  defp js(v), do: JSON.encode!(v)

  @doc "The reason a condition matched, or nil (condMatches)."
  def cond_matches(c, _r) when c in [nil, false], do: nil

  def cond_matches(c, r) when is_map(c) do
    out = "#{r.stdout}\n#{r.stderr}"

    with nil <- regex_match(c["regex"], out),
         nil <- exit_match(c["exit_code"], r.exit),
         nil <- exit_not_match(c["exit_code_not"], r.exit),
         nil <- json_match(c["json"], r.stdout) do
      nil
    end
  end

  def cond_matches(_, _), do: nil

  defp regex_match(re, out) when is_binary(re) and re != "" do
    case Regex.run(Regex.compile!(re, "m"), out) do
      [m | _] -> ~s(regex matched: "#{truncate(m, 80)}")
      _ -> nil
    end
  end

  defp regex_match(_, _), do: nil

  defp exit_match(nil, _), do: nil
  defp exit_match(_, nil), do: nil

  defp exit_match(codes, exit) do
    if exit in List.wrap(codes), do: "exit code #{exit}"
  end

  defp exit_not_match(codes, exit) when is_list(codes) and is_integer(exit) do
    if exit not in codes, do: "exit code #{exit} (not in #{Enum.join(codes, ",")})"
  end

  defp exit_not_match(_, _), do: nil

  defp json_match(%{"path" => p} = j, stdout) when is_binary(p) do
    case JSON.decode(stdout) do
      {:ok, v} ->
        keys = p |> String.replace(~r/^\$\.?/, "") |> String.split(".", trim: true)
        v = Enum.reduce(keys, v, fn k, acc -> dig(acc, k) end)
        if js(v) == js(j["equals"]), do: "json #{p} = #{js(v)}"

      _ ->
        nil
    end
  end

  defp json_match(_, _), do: nil

  defp dig(m, k) when is_map(m), do: Map.get(m, k)

  defp dig(l, k) when is_list(l) do
    case Integer.parse(k) do
      {i, ""} -> Enum.at(l, i)
      _ -> nil
    end
  end

  defp dig(_, _), do: nil

  @side_rules [
    {~r/(^|[;&|]\s*)(sudo\s+)?(rm|rmdir|shred|mv|cp|dd|truncate|chmod|chown|mkdir|touch|ln)\b/, "file changes"},
    {~r/(^|[^0-9&<>])>{1,2}\s*(?!\/dev\/null|&|\/tmp\/)\S/, "redirect into a file outside /tmp"},
    {~r/\b(tee)\b(?!\s+\/(dev\/null|tmp\/))/, "tee into a file"},
    {~r/\b(bsub|sbatch|qsub|srun|bkill|scancel|qdel)\b/, "compute_submit / job control"},
    {~r/\bgit\s+(push|commit|reset|checkout|clean|rebase|merge|tag)\b/, "git changes"},
    {~r/\b(scp|rsync|rclone|sftp)\b|\b(aws\s+s3\s+(cp|sync|mv|rm)|gsutil\s+(cp|mv|rm|rsync))\b|\bcurl\b[^|]*\s(-T|--upload-file|-F|--data|-d)\b/,
     "upload"},
    {~r/\b(npm|pip|pixi|conda|uv)\s+(install|publish|add|remove)\b|\btwine\s+upload\b|\bgh\s+release\b/,
     "install/publish"},
    {~r/\b(kill|pkill|killall)\b/, "process control"},
    {~r/\bsed\s+-i\b|\bperl\s+-i\b/, "in-place edit"}
  ]

  # ------------------------------------------------------------------ typed kinds
  # A kind fills check/done_when/fail_when/progress from a few fields, so the common
  # watches (an LSF job, a timer) need no hand-written shell or regex. Explicit fields win.

  @lsf_awk ~S"""
  awk '$1 ~ /^[0-9]+(\[[0-9]+\])?$/ {n++; if ($2=="DONE" && $3 ~ /^[1-9]/) e++; else if ($2=="DONE") d++; else if ($2=="EXIT") e++; else a++; next} /is not found/ {n++; l++; next} {o=$0} END {if (n==0) {print "jobs unknown: " o; exit 255} printf "jobs %d/%d finished: active=%d done=%d exit=%d lost=%d\n", d+e+l, n, a, d, e, l}'
  """

  defp expand_kind(%{"kind" => "job"} = s, bad), do: expand_job(s, bad)
  defp expand_kind(%{"kind" => "timer"} = s, bad), do: expand_timer(s, bad)
  defp expand_kind(%{"kind" => "file"} = s, bad), do: expand_file(s, bad)

  defp expand_kind(%{"kind" => k} = _s, bad) when k not in [nil, "", "check"],
    do: bad.("kind: job, timer, file, check (default) or a template: #{Enum.join(Templates.names(), ", ")}")

  defp expand_kind(s, _bad), do: s

  # c11 job verdict extras: output files to scan after the jobs finish, and the markers that fail a run
  defp job_outputs(s, bad) do
    outputs = List.wrap(s["outputs"])

    unless Enum.all?(outputs, &(is_binary(&1) and &1 != "" and not String.contains?(&1, "\n"))),
      do: bad.("outputs: a list of output file paths to scan for failure markers")

    markers = s["markers"]

    unless markers == nil or (is_list(markers) and Enum.all?(markers, &valid_regex?/1)),
      do: bad.("markers: a list of regexes that mark a failed run in an output")

    outputs
  end

  defp valid_regex?(r), do: is_binary(r) and match?({:ok, _}, Regex.compile(r))

  defp expand_job(s, bad) do
    ids = s["jobs"] |> List.wrap() |> Enum.map(&to_string/1)

    unless ids != [] and Enum.all?(ids, &Regex.match?(~r/^\d+(\[[\d,-]+\])?$/, &1)),
      do: bad.("jobs: one or more LSF job ids (digits) are required for kind job")

    host = s["host"]

    if host != nil and not (is_binary(host) and Regex.match?(~r/^[A-Za-z0-9.-]+$/, host)),
      do: bad.("host: a plain host name")

    outputs = job_outputs(s, bad)

    # c11 typed verdict only for a template watch or one that names outputs; a plain kind job keeps the old
    # regex verdict, query and baseline unchanged
    typed = s["template"] != nil or outputs != []
    # exit_code: a DONE job with a nonzero exit (a wrapper that hides its status) counts as exited
    fields = if typed, do: "jobid stat exit_code", else: "jobid stat"
    q = "bjobs -a -noheader -o '#{fields}' #{Enum.join(ids, " ")} 2>&1"
    q = if host, do: ~s(ssh -o BatchMode=yes -o ConnectTimeout=20 #{host} "#{q}" 2>&1), else: q

    Map.merge(
      %{
        "done_when" => %{"regex" => "active=0 done=[1-9]\\d* exit=0 lost=0"},
        "fail_when" => %{"regex" => "exit=[1-9]|lost=[1-9]"},
        "progress" => %{"regex" => "jobs (?<cur>\\d+)/(?<total>\\d+) finished", "source" => "check"},
        "every" => "2m"
      },
      s
    )
    # typed: the done/fail verdict is the pure job verdict (Verdict, c11 NoFalseDone), not the regexes above
    |> then(&if(typed, do: Map.merge(&1, %{"verdict" => "job", "outputs" => outputs}), else: &1))
    # the check is the hub's own fixed command (validated ids + host), run hub-side outside the
    # session's sandbox (Watch.run_cmd): never taken from the caller
    |> Map.put("check", "#{q} | #{String.trim(@lsf_awk)}")
  end

  defp expand_timer(s, bad) do
    now = System.system_time(:second)

    at =
      cond do
        is_binary(s["at"]) -> with(ms when is_integer(ms) <- parse_iso(s["at"]), do: div(ms, 1000))
        s["in"] != nil -> now + round(parse_duration(s["in"], 0))
        true -> nil
      end

    unless is_integer(at), do: bad.("timer: give at (ISO time) or in (duration like 30m)")

    Map.merge(
      %{
        "check" => ~s[test "$(date +%s)" -ge #{at} && echo "timer due" || echo "timer waiting until #{iso(at * 1000)}"],
        "done_when" => %{"regex" => "^timer due$"},
        "every" => "1m",
        "max_runtime" => max(at - now, 0) + 3600
      },
      s
    )
  end

  # a file the work writes when it ends: present -> done; with exit_code the file holds the exit status
  # (`cmd; echo $? > run.exit`), so 0 -> done and anything else -> failed; with contains, done needs that regex
  # in the file's last 64 KB
  defp expand_file(s, bad) do
    path = s["path"]

    unless is_binary(path) and path != "" and not String.contains?(path, ["'", "\n"]),
      do: bad.("path: the file to wait for (no quotes)")

    q = "'#{path}'"

    {check, done, fail} =
      cond do
        s["exit_code"] in [true, "true"] ->
          {~s{if [ -e #{q} ]; then echo "exit code $(tr -dc 0-9 < #{q} | head -c 5)"; else echo "file missing: #{path}"; fi},
           "^exit code 0$", "^exit code ([1-9]\\d*|)$"}

        is_binary(s["contains"]) ->
          {~s{if [ -e #{q} ]; then echo "file present"; tail -c 65536 #{q}; else echo "file missing: #{path}"; fi},
           s["contains"], nil}

        true ->
          {~s{if [ -e #{q} ]; then echo "file present: $(stat -c %s #{q}) bytes"; else echo "file missing: #{path}"; fi},
           "^file present", nil}
      end

    Map.merge(
      %{"check" => check, "done_when" => %{"regex" => done}, "every" => "1m"}
      |> then(&if(fail, do: Map.put(&1, "fail_when", %{"regex" => fail}), else: &1)),
      Map.drop(s, ["contains"])
    )
  end

  @doc "Read-only classification of a check command (sideEffectReason); nil = read-only."
  def side_effect_reason(cmd) do
    c = String.replace(to_string(cmd), ~r/\s+/, " ")
    Enum.find_value(@side_rules, fn {re, why} -> if Regex.match?(re, c), do: why end)
  end

  @secret ~r/((sk|ghp|xox[bp])-[A-Za-z0-9_-]{10,})|((token|key|secret|password)\S*[=: ]+)[A-Za-z0-9+\/_-]{24,}/i
  @ansi ~r/\x1b\[[0-9;]*[A-Za-z]/

  def clean(s) do
    s
    |> String.replace(@ansi, "")
    |> then(&Regex.replace(@secret, &1, fn _m, a, _b, c -> if a != "", do: "[redacted]", else: "#{c}[redacted]" end))
    |> String.split("\n")
    |> Enum.map_join("\n", &truncate(&1, 200))
  end

  def tail_bytes(s, n) do
    if byte_size(s) <= n, do: s, else: "…" <> utf8_tail(s, n)
  end

  defp utf8_tail(s, n) do
    t = binary_part(s, byte_size(s) - n, n)
    # drop broken leading continuation bytes
    case String.chunk(t, :valid) do
      [] -> ""
      chunks -> chunks |> Enum.drop_while(&(not String.valid?(&1))) |> Enum.join()
    end
  end

  # ------------------------------------------------------------------ spec

  @doc "normalize(): validates and fills a hub_watch spec. Raises ArgumentError with the TS message."
  def normalize(spec, opts \\ []) do
    min_every = Keyword.get(opts, :min_every, 15)
    bad = fn m -> raise ArgumentError, m end
    s = spec |> stringify() |> Templates.expand(bad) |> expand_kind(bad) |> required_fields(bad)
    {s, every} = timing(s, bad, min_every)
    check_regexes(s, bad)
    s = s |> stalled_when() |> idle_when(bad, every)

    unless s["on_owner_end"] in [nil, "remove", "keep"], do: bad.("on_owner_end: remove (default) or keep")
    s = Map.put_new(s, "wake_on", Templates.wake_on())
    s = if s["guard"] in [nil, ""], do: Map.put(s, "guard", "default"), else: s
    s = Map.put(s, "v", 3)
    check_read_only(s, bad)
    Polianka.Watches.Digest.validate(s["digest"], bad)
    s
  end

  defp required_fields(s, bad) do
    unless is_binary(s["name"]) and Regex.match?(~r/^[a-z0-9][a-z0-9-]{0,39}$/, s["name"]),
      do: bad.("name: slug [a-z0-9-]{1,40}")

    unless is_binary(s["check"]) and s["check"] != "", do: bad.("check: a read-only shell command is required")
    unless is_map(s["done_when"]), do: bad.("done_when: required ({regex?, exit_code?, json?})")
    unless is_binary(s["wake"]) and s["wake"] != "", do: bad.("wake: required — what you should do when woken")
    Map.put(s, "wake", truncate(s["wake"], 500))
  end

  defp timing(s, bad, min_every) do
    every = parse_duration(s["every"], 60)
    if every < min_every, do: bad.("every: at least #{min_every}s")
    s = Map.put(s, "every", every)
    asked = parse_duration(s["timeout"], min(every, 120))
    s = Map.put(s, "timeout", min(asked, 600))
    # `timeout` is the kill time of ONE check (at most 600 s). A caller who passes a longer one means "give up after
    # that long": with no max_runtime of its own it becomes the deadline, so the watch ends `expired` (a wake, "timed
    # out, condition not met") instead of running to the 14 d default
    deadline =
      if asked > 600 and s["max_runtime"] in [nil, ""], do: asked, else: parse_duration(s["max_runtime"], 14 * 86_400)

    {Map.put(s, "max_runtime", deadline), every}
  end

  defp check_regexes(s, bad) do
    for c <- [s["done_when"], s["fail_when"], s["progress"]], is_map(c), is_binary(c["regex"]) do
      case Regex.compile(c["regex"], "m") do
        {:ok, _} -> :ok
        {:error, {why, _}} -> bad.("bad regex #{c["regex"]}: #{why}")
      end
    end

    # a done/fail regex that matches empty output fires on any check: almost always a quoting or templating slip
    for k <- ["done_when", "fail_when"], c = s[k], is_map(c), is_binary(c["regex"]) do
      if Regex.match?(Regex.compile!(c["regex"], "m"), ""),
        do:
          bad.(
            "#{k}.regex #{inspect(c["regex"])} matches empty output, so it would fire on every check; use a regex that needs real text"
          )
    end
  end

  defp stalled_when(%{"stalled_when" => sw} = s) when is_map(sw),
    do: Map.put(s, "stalled_when", Map.put(sw, "no_log_growth", parse_duration(sw["no_log_growth"], 1800)))

  defp stalled_when(s), do: s

  defp idle_when(%{"idle_when" => %{} = iw} = s, bad, every) do
    unless is_binary(iw["cmd"]) and is_number(iw["threshold"]), do: bad.("idle_when: {cmd, threshold} required")

    Map.put(
      s,
      "idle_when",
      Map.merge(%{"below" => true}, iw)
      |> Map.merge(%{
        "for" => parse_duration(iw["for"], 1800),
        "grace" => parse_duration(iw["grace"], 1800),
        "every" => max(parse_duration(iw["every"], every), min(60, every))
      })
    )
  end

  defp idle_when(s, _bad, _every), do: s

  defp check_read_only(s, bad) do
    for {k, v} <- [
          {"check", s["check"]},
          {"idle_when.cmd", get_in(s, ["idle_when", "cmd"])},
          {"stalled_when.size_cmd", get_in(s, ["stalled_when", "size_cmd"])},
          {"digest.extra_cmd", s["digest"] && is_map(s["digest"]) && s["digest"]["extra_cmd"]}
        ],
        v not in [nil, false, ""] do
      if why = side_effect_reason(v),
        do:
          bad.(
            "check_has_side_effects: #{k} (#{why}) — checks must be read-only; put actions in your turn, not in the watch"
          )
    end
  end

  def stringify(m) when is_map(m), do: Map.new(m, fn {k, v} -> {to_string(k), stringify(v)} end)
  def stringify(l) when is_list(l), do: Enum.map(l, &stringify/1)
  def stringify(v), do: v

  @doc "A fresh armed watch (register)."
  def new_watch(spec, %{owner: owner, node: node} = caller, now, opts \\ []) do
    s = spec

    %{
      "id" => Keyword.get_lazy(opts, :id, fn -> "w_" <> Polianka.Tools.Id.ulid(now) end),
      "name" => s["name"],
      "title" => s["title"],
      "owner" => owner,
      "created_by" => %{"node" => node, "tool_call" => Map.get(caller, :tool_call)},
      "created_at" => iso(now),
      "updated_at" => iso(now),
      "spec" => s,
      "state" => "armed",
      "alerts" => fresh_alerts(),
      "checks" => checks_state(s["every"], nil, now + round(s["every"] * 1000)),
      "progress" => progress_state(nil, nil),
      "log" => log_state(s, now),
      "last_digest" => nil,
      "last_event" => nil,
      "owner_history" => [],
      "sandboxed" => Keyword.get(opts, :sandboxed, false),
      "edits" => [],
      "intent" => s["intent"],
      "ended_at" => nil,
      "end_reason" => nil,
      "idle_next_at" => if(is_map(s["idle_when"]), do: now + round(s["idle_when"]["grace"] * 1000))
    }
  end

  # the check counters of a watch that has not run yet (last_at: when a restored row last ran)
  defp checks_state(every, last_at, next_at) do
    %{
      "count" => 0,
      "last_at" => last_at,
      "last_exit" => nil,
      "last_ms" => nil,
      "next_at" => next_at,
      "interval_s" => every,
      "backoff_s" => 0,
      "last_excerpt" => nil
    }
  end

  defp progress_state(pct, eta) do
    %{
      "pct" => pct,
      "cur" => nil,
      "total" => nil,
      "label" => nil,
      "samples" => [],
      "eta" => eta,
      "rate_per_h" => nil
    }
  end

  defp log_state(spec, now) do
    %{
      "path" => get_in(spec, ["progress", "log_path"]) || get_in(spec, ["stalled_when", "log_path"]),
      "size" => nil,
      "grew_at" => iso(now)
    }
  end

  def fresh_alerts do
    %{
      "stalled" => %{"active" => false, "since" => nil, "alerted_at" => nil},
      "idle" => %{"active" => false, "since" => nil, "alerted_at" => nil, "below_since" => nil},
      "error" => %{"consecutive" => 0, "since" => nil, "alerted_at" => nil},
      "near_limit" => %{"alerted_at" => nil}
    }
  end

  @doc """
  Rebuild a watch from a projection `watches` row (node restart). Counters that the projection does not keep start
  over; the rearm runs a check within 5 s like TS `rearm()`.
  """
  def from_row(row, now) do
    spec = decode(row["spec"]) || %{}
    alerts = Map.merge(fresh_alerts(), decode(row["alerts"]) || %{})
    every = spec["every"] || 60

    %{
      "id" => row["id"],
      "name" => row["name"],
      "title" => row["title"],
      "owner" => row["owner"],
      "created_by" => %{"node" => row["owner"], "tool_call" => nil},
      "created_at" => row["created_at"] || iso(now),
      "updated_at" => row["updated_at"] || iso(now),
      "spec" => spec,
      "state" => row["state"] || "armed",
      "alerts" => alerts,
      "checks" => checks_state(every, row["last_check_at"], now + :rand.uniform(5000) - 1),
      "progress" => Map.put(progress_state(row["pct"], row["eta"]), "last_emitted_pct", row["pct"]),
      "log" => log_state(spec, now),
      "last_digest" => row["last_digest"],
      "last_event" => if(row["last_kind"], do: %{"kind" => row["last_kind"], "at" => row["updated_at"]}),
      "owner_history" => decode(row["owner_history"]) || [],
      "sandboxed" => row["sandboxed"] in [1, true],
      "edits" => [],
      "intent" => row["intent"],
      "ended_at" => row["ended_at"],
      "end_reason" => row["end_reason"],
      "idle_next_at" => if(is_map(spec["idle_when"]), do: now + round((spec["idle_when"]["every"] || every) * 1000)),
      "paused_s" => 0
    }
    |> resume(checkpoint_map(row), now)
    |> keep_held(row)
  end

  defp checkpoint_map(row) do
    case decode(row["checkpoint"]) do
      c when is_map(c) -> c
      _ -> nil
    end
  end

  # a pre-queue row's held wakes ride on the payload until Watches.Restore.held/2 queues them
  defp keep_held(w, row), do: put_held(w, held_rows(row))
  defp put_held(w, []), do: w
  defp put_held(w, hw), do: Map.put(w, "held_wakes", hw)

  @doc """
  Carry an armed projection row over to a v3 watch at hub restart. `{:ok, w, converted?}`: run `w`
  (`converted?` true when the row was pre-v3, i.e. its spec has no `"v" => 3`; the caller re-registers it).
  `{:close, w, why}`: the row cannot run and must be closed visibly. opts: `min_every`, `taken` (names armed).
  """
  def carryover(row, now, opts \\ []) do
    w = from_row(row, now)
    spec = w["spec"] || %{}
    taken = Keyword.get(opts, :taken, MapSet.new())
    started = parse_iso(w["created_at"]) || now
    v3? = spec["v"] == 3

    norm = carry_norm(w, spec, opts)

    cond do
      not is_binary(w["owner"]) or w["owner"] == "" ->
        {:close, w, "no owner"}

      MapSet.member?(taken, w["name"]) ->
        {:close, w, "another armed watch is already named #{w["name"]}"}

      match?({:error, _}, norm) ->
        {:close, w, "its spec does not convert to a v3 watch (#{elem(norm, 1)})"}

      now - started - (w["paused_s"] || 0) * 1000 > elem(norm, 1)["max_runtime"] * 1000 ->
        {:close, w, "it ran past its max_runtime (#{fmt_dur(elem(norm, 1)["max_runtime"])}) before the hub restarted"}

      v3? ->
        {:ok, w, false}

      true ->
        s = elem(norm, 1)
        w = w |> Map.put("spec", s) |> put_in(["checks", "interval_s"], s["every"]) |> Map.put("updated_at", iso(now))
        {:ok, w, true}
    end
  end

  defp carry_norm(w, spec, opts) do
    base = Map.merge(%{"name" => w["name"], "owner" => w["owner"]}, spec)
    {:ok, normalize(base, min_every: Keyword.get(opts, :min_every, 15))}
  rescue
    e in ArgumentError -> {:error, e.message}
  end

  @doc "The live state a checkpoint keeps, stamped with its time `at` (ms)."
  def checkpoint(w, now) do
    w |> Map.take(["checks", "progress", "log", "alerts", "idle_next_at", "paused_s"]) |> Map.put("at", now)
  end

  @resume_check_keys ~w(count last_at last_exit last_ms backoff_s last_excerpt fail_base)
  # resume a checkpoint: the time the node was down counts as paused (max_runtime, stall and idle clocks exclude it)
  defp resume(w, nil, _now), do: w

  defp resume(w, c, now) do
    down = max(now - (c["at"] || now), 0)
    shift = fn x -> if is_integer(x), do: x + down, else: x end

    checks =
      Map.merge(
        w["checks"],
        Map.take(c["checks"] || %{}, @resume_check_keys)
      )

    w
    |> Map.put("checks", checks)
    |> Map.put("progress", Map.merge(w["progress"], c["progress"] || %{}))
    |> Map.put("log", resume_log(w["log"], c["log"] || %{}, down))
    |> Map.put("alerts", Map.merge(w["alerts"], c["alerts"] || %{}))
    |> Map.put("idle_next_at", shift.(c["idle_next_at"]) || w["idle_next_at"])
    |> Map.put("paused_s", (c["paused_s"] || 0) + div(down, 1000))
    |> Map.merge(Map.take(c, ["paused_by", "paused_at"]))
  end

  defp resume_log(log, saved, down) do
    log = Map.merge(log, Map.take(saved, ["size"]))

    case parse_iso(saved["grew_at"]) do
      g when is_integer(g) -> Map.put(log, "grew_at", iso(g + down))
      _ -> log
    end
  end

  @doc "Held wakes of a pre-queue projection row (Watches.Restore): the `held` list (JSON text from SQLite or a term), else a list `held_wakes` of an older row."
  def held_rows(row) do
    case decode(row["held"]) || row["held_wakes"] do
      l when is_list(l) -> Enum.filter(l, &is_map/1)
      _ -> []
    end
  end

  defp decode(nil), do: nil
  defp decode(m) when is_map(m) or is_list(m), do: m

  defp decode(s) when is_binary(s) do
    case JSON.decode(s) do
      {:ok, v} -> v
      _ -> nil
    end
  end

  # ------------------------------------------------------------------ progress

  @doc "The watch's log file as vetted by the watch for this check (`vet_log/3`); nil: not readable."
  def log_file(w), do: get_in(w, ["log", "real"])

  @doc """
  Bug review MED: the BEAM reads a watch log only inside the owning session's folders. `roots` is a
  list of paths (`:any` = unrestricted, nil = refuse). Sets `log.real` to the realpath when the log
  resolves inside a root, else nil (and `log.refused` says why).
  """
  def vet_log(w, roots, cwd) do
    case w["log"]["path"] do
      p when is_binary(p) and p != "" ->
        case contained(p, roots, cwd) do
          {:ok, real} -> w |> put_in(["log", "real"], real) |> update_in(["log"], &Map.delete(&1, "refused"))
          {:error, why} -> w |> put_in(["log", "real"], nil) |> put_in(["log", "refused"], why)
        end

      _ ->
        put_in(w, ["log", "real"], nil)
    end
  end

  @doc "`{:ok, realpath}` when `path` (relative to `cwd`) resolves inside one of `roots`, else `{:error, why}`."
  def contained(path, :any, cwd), do: {:ok, Path.expand(path, cwd || "/")}
  def contained(_path, nil, _cwd), do: {:error, "owner session unknown"}

  def contained(path, roots, cwd) when is_list(roots) do
    real = fn p -> if File.exists?(p), do: Polianka.Guard.Paths.os_realpath(p) end
    abs = Path.expand(path, if(is_binary(cwd), do: cwd, else: "/"))

    case real.(abs) do
      nil ->
        {:error, "missing"}

      r ->
        if Enum.any?(roots, fn root ->
             (rr = is_binary(root) && real.(Path.expand(root))) && Polianka.Guard.Paths.inside?(r, rr)
           end),
           do: {:ok, r},
           else: {:error, "outside the session's folders"}
    end
  end

  def read_log_tail(nil, _), do: ""

  def read_log_tail(path, bytes) do
    with {:ok, %File.Stat{size: size}} <- File.stat(path),
         {:ok, fd} <- :file.open(path, [:read, :binary, :raw]) do
      n = min(bytes, size)

      try do
        case :file.pread(fd, size - n, n) do
          {:ok, data} -> data |> String.chunk(:valid) |> Enum.filter(&String.valid?/1) |> Enum.join()
          _ -> ""
        end
      after
        :file.close(fd)
      end
    else
      _ -> ""
    end
  end

  @doc "updateProgress: returns `{w, emit | nil}` where emit is `{payload, takeaway}` for a watch.event progress."
  def update_progress(w, r, now) do
    pg = w["spec"]["progress"]

    with %{"regex" => re} when is_binary(re) <- pg,
         src = progress_src(w, pg, r),
         %{} = g <- last_named(Regex.compile!(re, "m"), src),
         pct when is_number(pct) <- pct_of(g) do
      pct = Float.round(pct * 1.0, 1) |> intish()
      p = record_progress(w["progress"], g, pct, now)
      emit_progress(w, p, pct, now)
    else
      _ -> {w, nil}
    end
  end

  # the new percentage, label and sample series on the progress map, with the ETA fitted over the samples
  defp record_progress(p, g, pct, now) do
    samples = p["samples"] || []
    last = List.last(samples)

    samples =
      if last == nil or now - (parse_iso(hd(last)) || 0) >= 60_000,
        do: Enum.take(samples ++ [[iso(now), pct]], -50),
        else: samples

    p =
      Map.merge(p, %{
        "pct" => pct,
        "cur" => num(g["cur"]),
        "total" => num(g["total"]),
        "label" => blank_nil(g["label"]),
        "samples" => samples
      })

    p |> eta(samples, now, pct) |> record_steps(now)
  end

  # training steps (cur of a cur/total progress): when each new step was first seen, for the median step time that
  # drives the ETA and the stall rule (c11 training_run: stalled at 3x the median step time)
  defp record_steps(%{"cur" => cur} = p, now) when is_number(cur) do
    steps = p["steps"] || []

    steps =
      case List.last(steps) do
        [_, c] when c == cur -> steps
        _ -> Enum.take(steps ++ [[now, cur]], -20)
      end

    p = Map.put(p, "steps", steps)

    case {step_median_ms(p), p["total"]} do
      {m, total} when is_number(m) and is_number(total) and total > cur ->
        Map.put(p, "eta", iso(now + round((total - cur) * m)))

      _ ->
        p
    end
  end

  defp record_steps(p, _now), do: p

  @doc "The median time of one step (ms) over the recorded step changes, or nil below 3 intervals."
  def step_median_ms(p) when is_map(p) do
    per_step =
      (p["steps"] || [])
      |> Enum.chunk_every(2, 1, :discard)
      |> Enum.flat_map(fn [[t0, c0], [t1, c1]] -> if c1 > c0, do: [(t1 - t0) / (c1 - c0)], else: [] end)

    if length(per_step) >= 3, do: median(per_step)
  end

  def step_median_ms(_), do: nil

  defp median(xs) do
    s = Enum.sort(xs)
    n = length(s)
    if rem(n, 2) == 1, do: Enum.at(s, div(n, 2)), else: (Enum.at(s, div(n, 2) - 1) + Enum.at(s, div(n, 2))) / 2
  end

  # a progress event only on a first reading, a 5 point move, or any move after 15 min
  defp emit_progress(w, p, pct, now) do
    last_pct = p["last_emitted_pct"]
    last_at = parse_iso(p["last_emitted_at"]) || 0

    if last_pct == nil or abs(pct - last_pct) >= 5 or (pct != last_pct and now - last_at >= 15 * 60_000) do
      p = Map.merge(p, %{"last_emitted_pct" => pct, "last_emitted_at" => iso(now)})
      eta_s = if p["eta"], do: " · ETA #{String.slice(p["eta"], 11, 5)}Z", else: ""

      {Map.put(w, "progress", p),
       {%{"watch" => w["id"], "kind" => "progress", "digest" => nil, "pct" => pct, "eta" => p["eta"]},
        "watch #{w["name"]}: #{fmt_num(pct)}%#{eta_s}"}}
    else
      {Map.put(w, "progress", p), nil}
    end
  end

  defp progress_src(w, pg, r) do
    src = pg["source"] || if(pg["log_path"] || w["log"]["path"], do: "log", else: "check")
    if src == "log", do: read_log_tail(log_file(w), 256 * 1024), else: "#{r.stdout}\n#{r.stderr}"
  end

  defp last_named(re, src) do
    case Regex.scan(re, src, capture: :all_names) do
      [] -> nil
      l -> Enum.zip(Regex.names(re), List.last(l)) |> Map.new()
    end
  end

  defp pct_of(g) do
    cond do
      blank_nil(g["pct"]) != nil ->
        num(g["pct"])

      blank_nil(g["cur"]) != nil and blank_nil(g["total"]) != nil and (num(g["total"]) || 0) > 0 ->
        100 * num(g["cur"]) / num(g["total"])

      true ->
        nil
    end
  end

  defp blank_nil(""), do: nil
  defp blank_nil(v), do: v

  defp num(nil), do: nil
  defp num(""), do: nil

  defp num(s) do
    case Float.parse(s) do
      {f, _} -> intish(f)
      :error -> nil
    end
  end

  defp intish(f) when is_float(f), do: if(f == trunc(f), do: trunc(f), else: f)
  defp intish(i), do: i

  defp fmt_num(n), do: to_string(n)

  defp eta(p, samples, now, pct) do
    win = Enum.filter(samples, fn [t, _] -> now - (parse_iso(t) || 0) <= 6 * 3_600_000 end)

    if length(win) >= 3 do
      xs = Enum.map(win, fn [t, _] -> ((parse_iso(t) || 0) - now) / 3_600_000 end)
      ys = Enum.map(win, fn [_, y] -> y end)
      mx = Enum.sum(xs) / length(xs)
      my = Enum.sum(ys) / length(ys)

      {num, den} =
        Enum.zip(xs, ys)
        |> Enum.reduce({0, 0}, fn {x, y}, {a, b} -> {a + (x - mx) * (y - my), b + (x - mx) * (x - mx)} end)

      slope = if den != 0, do: num / den, else: 0

      Map.merge(p, %{
        "rate_per_h" => if(slope > 0, do: intish(Float.round(slope * 1.0, 1))),
        "eta" => if(slope > 0, do: iso(now + round((100 - pct) / slope * 3_600_000)))
      })
    else
      p
    end
  end

  # ------------------------------------------------------------------ digest / wake
  # the texts live in Polianka.Watches.Digest

  defdelegate error_hint(stderr), to: Polianka.Watches.Digest
  defdelegate digest(w, kind, r, trigger, now, owner_name), to: Polianka.Watches.Digest
  defdelegate wake_text(w, kind, digest, note, guard, now, owner_name), to: Polianka.Watches.Digest
  defdelegate wake_order(kind), to: Polianka.Watches.Digest
end
