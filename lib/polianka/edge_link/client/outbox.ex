defmodule Polianka.EdgeLink.Client.Outbox do
  @moduledoc """
  Durable-outbox helpers of `Polianka.EdgeLink.Client`: topic normalisation, draining the
  in-memory `unstored` rows into edge.db (with constraint handling) and the status banner.
  """
  require Logger
  alias Polianka.EdgeStore

  # Topic for an event published without one (a hub-wide event such as watch.guard has no node
  # and no topic). The outbox column is NOT NULL: one nil-topic row used to make every later
  # write of the group-commit transaction fail, so no event of any session was stored.
  @hub_topic "_hub"
  def norm_topic(topic) when is_binary(topic) and topic != "", do: topic
  def norm_topic(_), do: @hub_topic

  defp norm_row({sid, topic, ev, delta?}),
    do: {if(is_binary(sid), do: sid, else: to_string(sid)), norm_topic(topic), ev, delta?}

  @doc "True while the event `id` still waits in `unstored` (the store refused it)."
  def held?(st, id), do: Enum.any?(st.unstored, fn {_, _, ev, _} -> is_map(ev) and ev["id"] == id end)

  def drain_unstored(%{unstored: []} = st), do: st

  def drain_unstored(%{unstored: rows} = st) do
    # sanitised on every drain, so rows already held in memory by an older build drain too
    rows = Enum.map(rows, &norm_row/1)

    case EdgeStore.put_many(st.db, rows) do
      seqs when is_list(seqs) ->
        stored(st, seqs, [])

      {:error, e} ->
        if st.store_err == nil,
          do: Logger.error("edge.db write failed (#{length(rows)} events held in memory, retrying): #{inspect(e)}")

        if constraint?(e), do: drain_each(%{st | store_err: e}, rows), else: %{st | unstored: rows, store_err: e}
    end
  end

  # A constraint failure is deterministic (the same row fails again on every retry): write the
  # rows one by one and drop the rows that can never be stored, so they cannot block the rest.
  defp drain_each(st, rows) do
    {ok, held} = write_each(rows, &EdgeStore.put_many(st.db, [&1]))
    stored(st, ok, held)
  end

  @doc false
  # Writes `rows` one by one through `put` (row -> [seq] | {:error, e}). Returns {seqs, held}. A
  # row that can never be stored is dropped; a row held on a transient error keeps every later
  # row waiting behind it, so events are never stored out of order.
  def write_each(rows, put) do
    {ok, held} =
      Enum.reduce(rows, {[], []}, fn
        row, {ok, [_ | _] = held} ->
          {ok, [row | held]}

        {sid, _t, ev, _d} = row, {ok, held} ->
          case put.(row) do
            [seq] ->
              {[seq | ok], held}

            {:error, e} ->
              if constraint?(e) do
                Logger.error("edge.db dropped unstorable event #{sid}/#{ev["type"]} #{ev["id"]}: #{inspect(e)}")
                {ok, held}
              else
                {ok, [row | held]}
              end
          end
      end)

    {Enum.reverse(ok), Enum.reverse(held)}
  end

  defp constraint?(e), do: is_binary(e) and String.contains?(e, "constraint failed")

  defp stored(st, seqs, held) do
    st = %{st | count: st.count + length(seqs), unstored: held}

    st =
      if held == [] and st.store_err != nil,
        do:
          (
            Logger.info("edge.db writable again")
            %{st | store_err: nil}
          ),
        else: st

    if st.count > st.o.cap and st.banner == nil,
      do: Logger.error("edge outbox above #{st.o.cap} rows: core unreachable?")

    %{st | banner: if(st.count > st.o.cap, do: :outbox_full)}
  end

  def banner(%{refused: r}) when is_binary(r), do: "Core refused this edge: #{r} (upgrade the edge)"

  def banner(%{store_err: e, unstored: u}) when e != nil,
    do: "Edge store write failing (#{length(u)} events held in memory, retrying): #{inspect(e)}"

  def banner(%{core_behind: %{ack: a, acked: b, lost: l}}) when is_integer(a),
    do: "Core lost acked events (core ack #{a} < edge ack #{b}; #{l} not recoverable): core.db restored?"

  def banner(%{banner: :outbox_full, count: n}), do: "Outbox full (#{n} events waiting for core)"

  def banner(%{up: false, down_since: t}),
    do: "Core offline since #{DateTime.from_unix!(t, :millisecond) |> DateTime.to_iso8601()}"

  def banner(_), do: nil
end
