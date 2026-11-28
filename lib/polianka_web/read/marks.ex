defmodule PoliankaWeb.Read.Marks do
  @moduledoc """
  The kind-of-work marks of a session, read from its record (never set by hand):

    * `made`   - commits it made (`dev.committed` events and worktree commits)
    * `ran`    - jobs it submitted or watches it registered (`intent.recorded` of a compute submit, `watch.registered`)
    * `found`  - claims it wrote (`result.created` events)
    * `talked` - messages Lili sent it (`input.received` with actor human)

  Shown in the session header and on the Findings page, not in the sidebar.
  """
  alias Polianka.EventStore.Reader
  require Logger

  @keys ~w(made ran found talked)a
  @labels %{made: "made", ran: "ran", found: "found", talked: "talked"}
  @titles %{
    made: "commits it made",
    ran: "jobs it submitted or watches it set",
    found: "claims it wrote",
    talked: "messages from Lili"
  }

  def keys, do: @keys
  def label(k), do: Map.fetch!(@labels, k)
  def title(k), do: Map.fetch!(@titles, k)

  @doc "A mark with its count, only the ones that are above zero, in a fixed order: `[{:made, 3}, ...]`."
  def present(%{} = counts) do
    for k <- @keys, n = Map.get(counts, k) || Map.get(counts, to_string(k)) || 0, is_integer(n) and n > 0, do: {k, n}
  end

  def present(_), do: []

  @doc """
  Counts of the four marks of session `nid` (read from the event store). Zero for each on a failed read.
  """
  def counts(nid) when is_binary(nid) do
    from_store(nid)
  end

  def counts(_), do: zero()

  def zero, do: Map.new(@keys, &{&1, 0})

  # one SQL query per mark; payloads of large events are stored compressed, so only short markers in the
  # text payload (never the content) are matched
  @sql %{
    made:
      "SELECT count(*) FROM events WHERE node = ?1 AND (type = 'dev.committed' OR " <>
        "(type = 'worktree.changed' AND (payload LIKE '%\"op\":\"committed\"%' OR " <>
        "payload LIKE '%\"op\": \"committed\"%')))",
    ran:
      "SELECT count(*) FROM events WHERE node = ?1 AND (type = 'watch.registered' OR " <>
        "(type = 'intent.recorded' AND payload LIKE '%compute_submit%'))",
    found: "SELECT count(*) FROM events WHERE node = ?1 AND type = 'result.created'",
    talked:
      "SELECT count(*) FROM events WHERE node = ?1 AND type = 'input.received' AND " <>
        "(payload LIKE '%\"actor\":\"human\"%' OR payload LIKE '%\"actor\": \"human\"%')"
  }

  defp from_store(nid) do
    Map.new(@keys, fn k -> {k, count(Map.fetch!(@sql, k), nid)} end)
  catch
    _, _ ->
      Logger.warning("marks: reading the counts of #{nid} failed")
      zero()
  end

  defp count(sql, nid) do
    case Reader.q(Polianka.EventStore, sql, [nid], 5_000) do
      {:ok, [[n]]} when is_integer(n) -> n
      _ -> 0
    end
  catch
    _, _ ->
      Logger.warning("marks: a count for #{nid} failed")
      0
  end
end
