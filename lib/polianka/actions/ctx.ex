defmodule Polianka.Actions.Ctx do
  @moduledoc false
  # Shared helpers of the actions runtime: state persistence, dep calls and small record helpers.
  alias Polianka.Persist.Raw

  require Logger
  alias Polianka.Actions.Decl
  alias Polianka.Persist.Latest

  @keep_runs 100
  @keep_keys 200

  # queued to the state writer: the fsync and rename run off this process, a burst of saves is one write
  def save(st) do
    body = %{
      "runs" => Enum.take(st.runs, -@keep_runs),
      "queued" => st.queued,
      "cards" => st.cards,
      "grant_uses" => st.grant_uses,
      "keys" => Enum.take(st.keys, -@keep_keys)
    }

    w = Map.get(st, :wr) || Latest.new(st.file, :actions, :actions_state)
    Map.put(st, :wr, Latest.put(w, JSON.encode!(body)))
  end

  # a run's "running" record must be on disk before its job starts: a restart must never re-run it
  def save_sync(st) do
    st = save(st)
    _ = Latest.flush(st.wr)
    st
  end

  def safe(st, f) do
    f.()
  catch
    {:cmd_fail, code, msg} -> {{:error, code, msg}, st}
  end

  def fail!(code, msg), do: throw({:cmd_fail, code, msg})

  def ok(st, text, details, terminate \\ false), do: {{:ok, %{text: text, details: details, terminate: terminate}}, st}

  def read(st), do: Decl.read_file(Path.join(st.repo, ".pi/hub.json"))

  # the in-memory list is bounded like the saved one; a run still running is never dropped
  @doc false
  def trim_runs(%{runs: runs} = st) when length(runs) <= @keep_runs, do: st

  def trim_runs(%{runs: runs} = st) do
    recent = runs |> Enum.take(-@keep_runs) |> MapSet.new(& &1["id"])
    %{st | runs: Enum.filter(runs, &(&1["state"] == "running" or &1["id"] in recent))}
  end

  def live_run(st, name), do: (id = st.live[name]) && run_by_id(st, id)
  def run_by_id(st, id), do: Enum.find(st.runs, &(&1["id"] == id))
  def put_run(st, r), do: %{st | runs: Enum.map(st.runs, &if(&1["id"] == r["id"], do: r, else: &1))}

  def requesters(r),
    do:
      if((r["requesters"] || []) != [],
        do: r["requesters"],
        else: [%{"sid" => r["session"], "name" => r["session_name"], "ask" => r["ask"]}]
      )

  def intent_end(intent, outcome),
    do: %{"intent" => intent, "outcome" => outcome, "exit" => nil, "extracted" => %{}, "note" => nil}

  def cmd_hash(cmd) do
    norm = cmd |> String.split() |> Enum.join(" ")
    "sha1:" <> (:crypto.hash(:sha, norm) |> Base.encode16(case: :lower))
  end

  def who(st, sid) do
    sid
    |> lookup_who(st)
    |> then(fn
      %{manager: true} = w -> %{w | mode: Decl.requester_mode(true, w.mode, nil)}
      w -> w
    end)
  end

  defp lookup_who(sid, st) do
    if sid != nil and sid == st.root_sid do
      %{name: "manager", mode: "manager", manager: true}
    else
      case call(st, :who, [sid]) do
        nil -> nil
        m -> %{name: m[:name] || sid, mode: m[:mode], manager: m[:manager] == true}
      end
    end
  end

  def emit(st, type, node, payload, takeaway),
    do: call(st, :emit, [type, node, payload, takeaway && trunc(takeaway, 200)])

  def note(st, sid, text, wake \\ true), do: call(st, :note, [sid, text, wake])
  def manager_line(st, sid, text), do: if(sid != st.root_sid, do: call(st, :manager_line, [sid, text]))

  # a failing dep never takes the runtime down (TS: try/catch around every side effect)
  def call(st, dep, args) do
    apply(Map.fetch!(st.deps, dep), args)
  rescue
    e ->
      Logger.warning("actions #{dep}: #{Exception.message(e)}")
      nil
  catch
    :exit, r ->
      Logger.warning("actions #{dep}: exit #{inspect(r)}")
      nil
  end

  def append_log(nil, _), do: :ok

  def append_log(f, s),
    do:
      (
        File.mkdir_p(Path.dirname(f))
        Raw.append(:log, f, s <> "\n")
      )

  def rel(st, f), do: Path.relative_to(f || "", st.repo)
  def now(st), do: st.deps.now_ms.()
  def iso(st), do: iso_ms(now(st))
  def iso_ms(ms), do: ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()

  def ms_of(t) do
    case DateTime.from_iso8601(to_string(t)) do
      {:ok, dt, _} -> DateTime.to_unix(dt, :millisecond)
      _ -> 0
    end
  end

  def to_num(n) when is_number(n), do: n

  def to_num(s),
    do:
      (case Float.parse(to_string(s)) do
         {f, _} -> f
         _ -> 0
       end)

  def new_id(prefix),
    do:
      "#{prefix}_#{:erlang.unique_integer([:positive]) |> Integer.to_string(36) |> String.downcase()}#{:crypto.strong_rand_bytes(4) |> Base.encode16(case: :lower)}"

  def trunc(s, n), do: if(String.length(s) > n, do: String.slice(s, 0, n - 1) <> "…", else: s)

  def add_requester(rec, me) do
    rs = rec["requesters"] || [%{"sid" => rec["session"], "name" => rec["session_name"], "ask" => rec["ask"]}]
    rs = if Enum.any?(rs, &(&1["sid"] == me["sid"])), do: rs, else: rs ++ [me]
    Map.put(rec, "requesters", rs)
  end
end
