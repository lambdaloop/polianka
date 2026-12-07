defmodule Polianka.Pages.Checks do
  @moduledoc """
  Monitor checks for lane L (spec c14 gate 5): each returns a count that must stay zero, read from a real topic
  store. The monitors page (lane I) calls `run/1`; the tests call the checks on the stores they built.

    * `view_holes`   transcript entries with no live view row, or view rows marked live with no entry
                     (`DisplayNoHole`: a page reading by cursor would miss them)
    * `view_ahead`   view rows whose `seq` is above `view_meta.seq` (a cursor at the meta seq would skip them)
    * `page_stuck`   page records whose seen half is missing or older than the wanted one (`DisplayCurrent`
                     needs the home to serve its pages); pass `now_ms:` and `grace_ms:` to count only old ones
  """
  alias Polianka.Pages.Views
  alias Polianka.Records.Store

  @spec run(Views.store(), keyword) :: %{atom => non_neg_integer | {:error, term}}
  def run(store, opts \\ []),
    do: %{view_holes: view_holes(store, opts), view_ahead: view_ahead(store, opts), page_stuck: page_stuck(store, opts)}

  @spec view_holes(Views.store(), keyword) :: non_neg_integer | {:error, term}
  def view_holes(store, opts \\ []) do
    count(
      store,
      """
      SELECT (SELECT count(*) FROM entities e WHERE e.kind = 'transcript_entry' AND e.topic IS NOT NULL AND NOT EXISTS (
                SELECT 1 FROM view_transcript v
                WHERE v.session = e.topic AND v.entry_id = substr(e.id, length(e.topic) + 2) AND v.gone = 0))
           + (SELECT count(*) FROM view_transcript v WHERE v.gone = 0 AND NOT EXISTS (
                SELECT 1 FROM entities e WHERE e.kind = 'transcript_entry' AND e.id = v.session || '/' || v.entry_id))
      """,
      opts
    )
  end

  @spec view_ahead(Views.store(), keyword) :: non_neg_integer | {:error, term}
  def view_ahead(store, opts \\ []) do
    count(store, "SELECT count(*) FROM view_transcript WHERE seq > (SELECT seq FROM view_meta WHERE one = 1)", opts)
  end

  @spec page_stuck(Views.store(), keyword) :: non_neg_integer
  def page_stuck(store, opts \\ []) do
    now = opts[:now_ms]
    grace = Keyword.get(opts, :grace_ms, 0)

    store
    |> Store.list(kind: "page", half: "wanted")
    |> Enum.reject(&Polianka.Records.Record.ending?/1)
    |> Enum.count(fn w ->
      old? = is_nil(now) or now - w.updated_ms > grace
      old? and not Store.caught_up?(Store.pair(store, "page", w.id))
    end)
  end

  defp count(store, sql, opts) do
    case Views.q(store, sql, [], opts) do
      {:ok, [[n]]} -> n
      {:error, r} -> {:error, r}
    end
  end
end
