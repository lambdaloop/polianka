defmodule Polianka.Root.Server.Base do
  @moduledoc false

  require Logger
  alias Polianka.Persist.Latest

  # J55 (TS phaseAt): startup phase timings, ms since the node started; first occurrence kept, logged as `timing <phase> <ms>`
  def phase(st, name) do
    if Map.has_key?(st.timings || %{}, name) do
      st
    else
      {ms, _} = :erlang.statistics(:wall_clock)
      Logger.info("root #{st.topic}: timing #{name} #{ms}")
      %{st | timings: Map.put(st.timings || %{}, name, ms)}
    end
  end

  def notice_line(st, text, subject \\ nil) do
    Logger.warning("root #{st.topic}: #{text}")
    # like pi's triggerTurn:false: held in memory, rides the next message the manager gets.
    # With a subject, a newer notice on that subject replaces the older one (keep-last: the older one is stale).
    line = "[polianka] " <> to_string(text)
    kept = Enum.reject(st.notices || [], &(subject != nil and match?({^subject, _}, &1)))
    %{st | notices: Enum.uniq(kept ++ [{subject, line}]) |> Enum.take(-20)}
  end

  def save(st, clean \\ false) do
    data = %{
      "clean" => clean,
      "root_sid" => st.root_sid,
      "pending" => st.q.pending,
      "inflight" => st.q.inflight,
      "wakes" => st.wakes,
      "obligations" => st.obl,
      "ledger_lines" => st.ledger,
      "view" => st.view,
      "held" => st.held,
      "stale_attempts" => st.watch.attempts,
      "resume" => st.resume
    }

    # encode here (cheap), write off the call path: a newer save replaces a pending one
    w = st.wr || Latest.new(st.file, st.topic, :root_state)
    %{st | wr: Latest.put(w, JSON.encode!(data))}
  end

  def now(st), do: (st.o[:now] || fn -> System.os_time(:millisecond) end).()

  def safe(f),
    do:
      (try do
         f.()
       catch
         _, _ -> nil
       end)

  # callbacks are funs or {mod, fun, extra_args} (extra args first): an MFA survives hot loads of the
  # module that built it, a closure held in this long-lived state does not (its code gets purged)
  def cb({m, f, a}, args), do: apply(m, f, a ++ args)

  def cb(f, args) when is_function(f), do: apply(f, args)

  def run_task(f) do
    Task.Supervisor.start_child(Polianka.Tasks, fn ->
      try do
        f.()
      catch
        k, e -> Logger.warning("root task #{k}: #{inspect(e, limit: 5)}")
      end
    end)
  end

  def cb_call({m, f, a}, args), do: apply(m, f, a ++ args)

  def cb_call(fun, args) when is_function(fun), do: apply(fun, args)
end
