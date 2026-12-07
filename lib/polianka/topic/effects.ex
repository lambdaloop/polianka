defmodule Polianka.Topic.Effects do
  @moduledoc """
  What a topic server does after it folded events: the PubSub broadcasts (topic page, page cache, the debounced
  "topics changed" tick), waking a manager for a delegated card and the debounced dev/ auto-commit.
  Moved out of Polianka.Topic.Server; every function takes the server's state map and runs in its process.
  """

  alias Polianka.Topic.Write

  def broadcast(_st, []), do: :ok

  def broadcast(st, evs) do
    if Process.whereis(Polianka.PubSub) do
      Phoenix.PubSub.broadcast(Polianka.PubSub, "topic:" <> st.topic, {:events, evs})
    end

    broadcast_folds(st, evs)

    # the home row (last_event_at, attention, rollup) moves with the "topics" table: the sidebar and the home page
    # reload on its `{:table_folded, ...}` announcement (Topic.TableSync), no per-fold "topics" broadcast

    :ok
  rescue
    _ -> :ok
  end

  @doc "Only the page-cache invalidation of `broadcast/2` (a merge import: pages reload on `announce_all`)."
  def broadcast_folds(_st, []), do: :ok

  def broadcast_folds(st, evs) do
    # cached page reads of this topic are out of date now (PoliankaWeb.PageCache)
    # with the batch's event types, so it can keep entries a batch of transcript-only events leaves as they were
    if Process.whereis(Polianka.PubSub) do
      kinds = evs |> Enum.map(&(is_map(&1) && &1["type"])) |> Enum.uniq()
      Phoenix.PubSub.broadcast(Polianka.PubSub, "topic_folds", {:folded, st.topic, kinds})
    end

    :ok
  end

  @doc false
  # which fresh event (if any) triggers a dev/ auto-commit: `{reason, node}` or nil
  def dev_trigger(fresh) do
    cond do
      e = Enum.find(fresh, &(&1["type"] == "turn.ended")) -> {"auto", e["node"]}
      Enum.any?(fresh, &(&1["type"] == "ledger.appended")) -> {"ledger", nil}
      true -> nil
    end
  end

  # the topic list changed (a topic server came up): at most one "topics" broadcast per second per topic
  # (leading edge, plus one trailing broadcast)
  @topics_changed_ms 1000
  def topics_changed do
    now = System.monotonic_time(:millisecond)
    last = Process.get(:topics_changed_at, now - @topics_changed_ms)

    cond do
      now - last >= @topics_changed_ms ->
        broadcast_topics_changed(now)

      Process.get(:topics_changed_pending) ->
        :ok

      true ->
        Process.put(:topics_changed_pending, true)
        Process.send_after(self(), :topics_changed, @topics_changed_ms - (now - last))
    end

    :ok
  end

  def broadcast_topics_changed(now) do
    Process.put(:topics_changed_at, now)
    Process.delete(:topics_changed_pending)
    if Process.whereis(Polianka.PubSub), do: Phoenix.PubSub.broadcast(Polianka.PubSub, "topics", {:topics_changed})
    :ok
  rescue
    _ -> :ok
  end

  # Native topics: a new card from a session under an active delegation wakes the manager (TS
  # root.ts wakeForDelegatedCard). Delivered off-process via MFA so the server never blocks.
  # A moved topic is only a copy here (the hub following its topic node): the node wakes for its own cards, a wake
  # from the copy writes a record no runner here advances (stuck past its deadline) and sends the wake twice.
  def wake_delegated(%{native: nil}, _fresh), do: :ok

  def wake_delegated(st, fresh) do
    if Map.get(Polianka.Topic.Owner.marks(), st.topic) != :moved, do: wake_cards(st, fresh)
    :ok
  end

  defp wake_cards(st, fresh) do
    for %{"type" => "ask.created", "payload" => %{"id" => id}} <- fresh,
        ask = Enum.find(st.proj_mod.rows(st.proj, "asks"), &(&1["id"] == id)),
        ask != nil do
      # records build lane D2: Switch mode "old" keeps this Bg loop, "shadow" adds the wake record, "new" the record
      Polianka.Records.D2.card_wake(st.store_name, st.topic, ask, fn ->
        Polianka.Bg.start(
          "topic #{st.topic} card wake",
          {Polianka.Topic.CardWake, :run, [st.proj, st.topic, ask, Write.now_iso()]}
        )
      end)
    end
  end

  # R43/X10: a turn end or a human ledger write marks dev/ dirty; the repo's debouncer commits later and reports back
  # (TS root.ts devTouch: "turn end" -> reason auto, ledger writes -> reason ledger, node null)
  def dev_touch(st, fresh) do
    with true <- Map.get(st, :native) != nil and Polianka.Config.get(:dev_autocommit),
         {reason, node} <- dev_trigger(fresh),
         f when is_binary(f) <- topic_folder(st),
         true <- Polianka.Fs.dir?(Path.join(f, "dev")) do
      Polianka.Root.DevRepo.touch(f, reason, node, {__MODULE__, :dev_committed, [self()]})
    end

    :ok
  rescue
    _ -> :ok
  end

  @doc false
  def dev_committed(pid, res), do: send(pid, {:dev_committed, res})

  def topic_folder(st) do
    case Enum.find(st.proj_mod.rows(st.proj, "topics"), &(&1["id"] == st.topic)) do
      %{"folder" => f} when is_binary(f) and f != "" -> f
      _ -> nil
    end
  end
end
