defmodule Polianka.Root.Server.Recovery do
  @moduledoc false

  require Logger
  import Polianka.Root.Server.Base
  alias Polianka.Root.MgrQueue
  alias Polianka.Root.Obligations
  alias Polianka.Root.Server.{Outbox}

  def obl_view(st) do
    %{
      root_sid: st.root_sid,
      asks: st.view["asks"] || [],
      actions_queued: st.view["actions_queued"] || [],
      children: st.view["obligation_children"] || [],
      store: st.obl
    }
  end

  def view(st, children) do
    Map.merge(
      %{
        "topic" => %{"name" => st.topic, "title" => st.topic, "settings" => %{}},
        "presence" => %{},
        "autonomy" => %{},
        "actions" => %{},
        "tv" => [],
        "tasks" => %{},
        "ext_version" => "0.1.0",
        "dir_key" => st.topic,
        "repo" => st.o[:repo] || Path.dirname(st.file)
      },
      st.view
    )
    |> Map.merge(%{"root_sid" => st.root_sid, "children" => children, "ledger_lines" => st.ledger, "now" => now(st)})
    |> Map.merge(obl_fields(st))
  end

  # R13 (TS root.ts recovery briefing): after a restart one recovery.briefing event on the root session
  # and one polianka.recovery line to the manager listing who waits on whom; nothing to report, no line
  def recovery(%{root_sid: nil} = st, _clean), do: st

  def recovery(st, clean?) do
    n = now(st)
    v = obl_view(st)
    owed = Obligations.lines(v, nil, n)
    asks = length(st.view["asks"] || [])
    # G40/B85 (TS root.ts recovery triage): close harmless/stale in-doubt intents, wake live owners to
    # settle theirs, hand the rest to the manager; nothing is addressed to Lili
    plan =
      Polianka.Intents.Triage.plan(
        Enum.filter(st.view["intents"] || st.view["in_doubt"] || [], &is_map/1),
        &intent_owner(st, &1),
        n
      )

    if e = st.o[:emit] do
      for {type, node, payload} <- plan.events,
          do:
            (try do
               cb(e, [type, node || st.root_sid, payload])
             catch
               k, x -> Logger.warning("root #{st.topic}: #{type} #{k} #{inspect(x, limit: 5)}")
             end)
    end

    st =
      Enum.reduce(plan.wakes, st, fn {node, text}, st ->
        Outbox.deliver_async(st, {:resume, node}, node, text, "follow_up")
      end)

    intents = length(plan.events)
    pend = length(st.q.pending) + length(st.q.inflight)

    for_mgr =
      ([
         if(asks > 0, do: "#{asks} open ask#{if asks == 1, do: "", else: "s"} still wait for an answer."),
         if(plan.closed != [], do: "Closed as unknown: " <> Enum.join(plan.closed, "; ") <> "."),
         if(plan.handed != [], do: "Owners asked to settle: " <> Enum.join(plan.handed, "; ") <> ".")
       ] ++
         plan.for_manager ++ [if(st.held != [], do: "The root is on hold.")])
      |> Enum.reject(&is_nil/1)

    bits =
      [if(pend > 0, do: "#{pend} manager message#{if pend == 1, do: "", else: "s"} re-queued")]
      |> Enum.reject(&is_nil/1)

    hm = n |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601() |> String.slice(11, 5)

    header =
      "**Recovery — restarted #{hm}Z#{if clean?, do: "", else: " after an unclean exit"}#{Enum.map_join(bits, "", &" · #{&1}")}.**"

    mgr? = owed != [] or for_mgr != []

    md =
      Enum.join(
        [header] ++
          if(owed != [], do: [""] ++ owed, else: []) ++
          if(for_mgr != [], do: ["", "For the manager:"] ++ Enum.map(for_mgr, &"- #{&1}"), else: []),
        "\n"
      )

    payload = %{
      "briefing_md" => md,
      "generated_at" => Polianka.Root.Text.iso(n),
      "clean_shutdown" => clean?,
      "resumes_require_choice" => false,
      "waits" => Obligations.list(v, n),
      "open_asks" => asks,
      "in_doubt" => intents,
      "requeued" => pend,
      "checklist_ask" => nil
    }

    if e = st.o[:emit],
      do:
        (try do
           cb(e, ["recovery.briefing", st.root_sid, payload])
         catch
           k, x -> Logger.warning("root #{st.topic}: recovery.briefing #{k} #{inspect(x, limit: 5)}")
         end)

    if mgr? or bits != [],
      do: %{
        st
        | q:
            MgrQueue.add(st.q, %{
              "key" => "recovery",
              "kind" => "recovery",
              "needs" => false,
              "at" => Polianka.Root.Text.iso(n),
              "line" => "[polianka.recovery]\n" <> md
            })
      },
      else: st
  end

  def intent_owner(st, node) do
    cond do
      node == nil ->
        nil

      node == st.root_sid ->
        %{"name" => "manager", "state" => "manager"}

      true ->
        case Enum.find(st.view["obligation_children"] || [], &(get_in(&1, ["s", "id"]) == node)) do
          %{"s" => s} ->
            state = if Polianka.Intents.Triage.session_action(s) == :none, do: "done", else: "live"
            %{"name" => s["name"] || node, "state" => state}

          _ ->
            nil
        end
    end
  end

  # TS root.ts: who waits on whom (recovery briefing / compaction refresh) and the manager's waiting_on
  def obl_fields(%{root_sid: nil}), do: %{}

  def obl_fields(st) do
    v = obl_view(st)
    n = now(st)

    %{
      "obligations" => Obligations.list(v, n),
      "obligation_lines" => Obligations.lines(v, nil, n),
      "manager_waiting_on" => Obligations.for_session(v, st.root_sid, n)
    }
  end
end
