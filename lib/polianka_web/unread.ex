defmodule PoliankaWeb.Unread do
  @moduledoc """
  What Lili has not looked at yet, per session (the old hub's "new report" marker, plus unseen turn ends).

  A session is *unread* when, since the last time its page or its report was opened,
    * its report changed (a new claim, note or post, or a report revision): kind `:report`, with a count, or
    * a turn ended while she was not looking: kind `:ended`.
  Opening the session page or its report page calls `mark/1` (the old hub's `last_seen` + `report_seen`).

  State is one ISO time per node in the event store's meta table (`viewed:<nid>`), mirrored in a
  public ETS table so a sidebar rebuild costs no store call per session. `unread:baseline` is the time the
  feature first ran: anything older counts as seen, so the first deploy does not light every session.
  """

  @tab :polianka_unread

  # ------------------------------------------------------------------ marking

  @doc "Record that the node (session page or its report) was just looked at; refresh sidebars."
  def mark(nid, opts \\ []) when is_binary(nid) or is_integer(nid) do
    nid = to_string(nid)
    now = DateTime.utc_now() |> DateTime.truncate(:millisecond)
    iso = DateTime.to_iso8601(now)
    us = DateTime.to_unix(now, :microsecond)
    tab()
    prev = cached(nid)

    if is_nil(prev) or us > prev do
      :ets.insert(@tab, {nid, us})
      persist("viewed:" <> nid, iso)
      if Keyword.get(opts, :broadcast, true), do: refresh_sidebars()
    end

    :ok
  end

  @doc "Drop the shared sidebar copy and ask every open page to reload it."
  def refresh_sidebars do
    PoliankaWeb.Sidebar.invalidate()
    if Process.whereis(Polianka.PubSub), do: Phoenix.PubSub.broadcast(Polianka.PubSub, "topics", {:topics_changed})
    :ok
  rescue
    _ -> :ok
  end

  # ------------------------------------------------------------------ state

  @doc """
  Unread state of one session: `%{kind: nil | :report | :ended, n: count}`.

    * `turn_at` - ISO time its last turn ended (or nil)
    * `working?` - a turn is running now (an ended turn is not "unseen" while the next one runs)
    * `stamps` - `[{:item | :rev, iso}]` report changes: results and posts count one each, a report
      revision counts as one change when nothing else changed
  """
  def state(nid, turn_at, working?, stamps) do
    v = viewed(nid)
    items = Enum.count(stamps, fn {k, at} -> k == :item and us(at) > v end)
    revs = Enum.count(stamps, fn {k, at} -> k == :rev and us(at) > v end)
    n = if items > 0, do: items, else: min(revs, 1)

    cond do
      n > 0 -> %{kind: :report, n: n}
      not working? and us(turn_at) > v -> %{kind: :ended, n: 0}
      true -> %{kind: nil, n: 0}
    end
  end

  @doc "Microseconds the node was last viewed, never before the baseline."
  def viewed(nid) do
    nid = to_string(nid)
    tab()
    max(cached(nid) || load(nid), baseline())
  end

  @doc "Microseconds the node was last opened, 0 when never (not clamped to the baseline)."
  def opened(nid) do
    nid = to_string(nid)
    tab()
    cached(nid) || load(nid)
  end

  @doc "Unix microseconds of an ISO time; 0 when missing or unparsable."
  def us(at) when is_binary(at) and at != "" do
    case DateTime.from_iso8601(at) do
      {:ok, d, _} -> DateTime.to_unix(d, :microsecond)
      _ -> 0
    end
  end

  def us(_), do: 0

  # ------------------------------------------------------------------ storage

  defp baseline do
    case :ets.lookup(@tab, :baseline) do
      [{_, us}] ->
        us

      _ ->
        case meta_get("unread:baseline") do
          {:ok, v} when is_binary(v) and v != "" ->
            keep(us(v))

          {:ok, _} ->
            now = DateTime.utc_now() |> DateTime.truncate(:millisecond)
            persist("unread:baseline", DateTime.to_iso8601(now))
            keep(Polianka.Config.get(:test_unread_baseline) || DateTime.to_unix(now, :microsecond))

          # store busy or absent: treat everything older than now as seen for this call only
          _ ->
            Polianka.Config.get(:test_unread_baseline) || System.os_time(:microsecond)
        end
    end
  end

  defp keep(us) do
    :ets.insert(@tab, {:baseline, us})
    us
  end

  defp cached(nid) do
    case :ets.lookup(@tab, nid) do
      [{_, us}] -> us
      _ -> nil
    end
  end

  # miss: one store read, cached (also when never viewed, as 0)
  defp load(nid) do
    case meta_get("viewed:" <> nid) do
      {:ok, v} ->
        us = us(v)
        :ets.insert_new(@tab, {nid, us})
        us

      _ ->
        0
    end
  end

  defp meta_get(k) do
    case Polianka.Topic.store().meta_get(Polianka.Topic.store_name(), k) do
      {:ok, v} -> {:ok, v}
      _ -> :error
    end
  rescue
    _ -> :error
  catch
    :exit, _ -> :error
  end

  defp persist(k, v) do
    Task.start(fn ->
      try do
        Polianka.Topic.store().meta_put(Polianka.Topic.store_name(), k, v)
      rescue
        _ -> :ok
      catch
        :exit, _ -> :ok
      end
    end)

    :ok
  end

  # The table is owned by a process that never exits, so it survives the LiveView or Task that
  # happened to create it (and hot code reloads).
  defp tab do
    case :ets.whereis(@tab) do
      :undefined ->
        me = self()
        ref = make_ref()

        spawn(fn ->
          try do
            :ets.new(@tab, [:named_table, :public, :set, read_concurrency: true])
            send(me, {ref, :ok})
            Process.sleep(:infinity)
          rescue
            ArgumentError -> send(me, {ref, :ok})
          end
        end)

        receive do
          {^ref, :ok} -> :ok
        after
          1_000 -> :ok
        end

        @tab

      _ ->
        @tab
    end
  end
end
