defmodule Polianka.Blobs.Derive.Warm do
  @moduledoc """
  Makes the derivatives of media blobs ahead of the first request, one blob at a time and unhurried:
  `thumb480` for images and `poster` and `stream` (the light rendition) for videos. New blobs are noted by
  `Polianka.Blobs` when they are stored and go first; after a minute a backfill walks the blob index from
  the newest row to the oldest and queues what has no derivative yet (and is not a recent failure or a
  clip that is already light). Existing files are skipped without waiting, so a restart resumes where the
  disk stands. Only the core role runs it (`Polianka.Application`); on other nodes `note/3` is a no-op.
  """
  use GenServer

  require Logger

  alias Polianka.Blobs
  alias Polianka.Blobs.Derive
  alias Polianka.EventStore

  @pace_ms 2_000
  @first_ms 60_000
  @page 25
  @top 9_223_372_036_854_775_807

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @doc "A blob was stored: derive its media kinds soon, before older ones."
  def note(sha, mime, store), do: GenServer.cast(__MODULE__, {:note, sha, mime, store})

  @doc "The derivative kinds worth making ahead of time for a blob of `mime`."
  def kinds_for(mime) when is_binary(mime) do
    cond do
      String.starts_with?(mime, "image/") -> ["thumb480"]
      String.starts_with?(mime, "video/") -> ["poster", "stream"]
      true -> []
    end
  end

  def kinds_for(_), do: []

  @impl true
  def init(opts) do
    st = %{
      q: :queue.new(),
      busy: nil,
      cursor: @top,
      store: opts[:store],
      pace: Keyword.get(opts, :pace_ms, @pace_ms),
      run: opts[:run],
      backfill: Keyword.get(opts, :first_ms, @first_ms)
    }

    if st.backfill != :off, do: Process.send_after(self(), :backfill, st.backfill)
    {:ok, st}
  end

  @impl true
  def handle_cast({:note, sha, mime, store}, st) do
    send(self(), :tick)
    {:noreply, %{st | q: :queue.in_r({sha, mime, store}, st.q)}}
  end

  @impl true
  def handle_info(:backfill, st), do: {:noreply, fill(st)}

  def handle_info(:tick, %{busy: nil} = st) do
    case next(st) do
      {nil, st} ->
        {:noreply, if(st.backfill == :off, do: st, else: fill(st))}

      {{sha, mime, store, kinds}, st} ->
        task =
          Task.Supervisor.async_nolink(Polianka.Tasks, fn ->
            Enum.each(kinds, fn kind -> run(st, sha, kind, mime, store) end)
          end)

        {:noreply, %{st | busy: task.ref}}
    end
  end

  def handle_info(:tick, st), do: {:noreply, st}

  def handle_info({ref, _}, %{busy: ref} = st) do
    Process.demonitor(ref, [:flush])
    {:noreply, done(st)}
  end

  def handle_info({:DOWN, ref, :process, _, _}, %{busy: ref} = st), do: {:noreply, done(st)}
  def handle_info(_, st), do: {:noreply, st}

  defp done(st) do
    Process.send_after(self(), :tick, st.pace)
    %{st | busy: nil}
  end

  # The first queued blob that still lacks a derivative; cached ones are dropped without a pause.
  defp next(st) do
    case :queue.out(st.q) do
      {:empty, _} ->
        {nil, st}

      {{:value, {sha, mime, store}}, q} ->
        st = %{st | q: q}

        case todo(sha, mime, store) do
          [] -> next(st)
          kinds -> {{sha, mime, store, kinds}, st}
        end
    end
  end

  defp todo(sha, mime, store) do
    mime = mime || sniff(sha, store)
    opts = [store: store]

    if local?(sha, opts),
      do: Enum.reject(kinds_for(mime), &Derive.cached?(sha, &1, opts)),
      else: []
  end

  defp local?(sha, opts) do
    case Blobs.blobs_dir(opts) do
      {:ok, dir} -> File.regular?(Blobs.path(dir, sha))
      _ -> false
    end
  end

  # Blobs stored without a mime: an MP4 gives itself away by its `ftyp` box.
  defp sniff(sha, store) do
    with true <- local?(sha, store: store),
         {:ok, path, _} <- Blobs.plain(sha, store: store),
         {:ok, <<_::binary-4, "ftyp", _::binary>>} <- File.open(path, [:read, :binary], &IO.binread(&1, 12)) do
      "video/mp4"
    else
      _ -> nil
    end
  end

  # The next page of older blob rows when the queue has run dry; no rows left ends the backfill.
  defp fill(st) do
    sql = "SELECT rowid, sha256, mime FROM blobs WHERE rowid < ?1 ORDER BY rowid DESC LIMIT #{@page}"

    case EventStore.Reader.q(st.store, sql, [st.cursor], 10_000) do
      {:ok, [_ | _] = rows} ->
        q = Enum.reduce(rows, st.q, fn [_, sha, mime], q -> :queue.in({sha, mime, st.store}, q) end)
        send(self(), :tick)
        %{st | q: q, cursor: rows |> List.last() |> hd()}

      {:ok, []} ->
        %{st | backfill: :off}

      _ ->
        Process.send_after(self(), :backfill, 60_000)
        st
    end
  rescue
    e -> retry_backfill(st, e)
  catch
    :exit, e -> retry_backfill(st, e)
  end

  defp retry_backfill(st, why) do
    Logger.warning("blob warm: reading the blob index failed, retrying in 60 s: #{inspect(why)}")
    Process.send_after(self(), :backfill, 60_000)
    st
  end

  defp make(sha, kind, mime, store), do: Derive.get(sha, kind, mime, store: store)

  # production keeps no fun in state; a test may inject :run
  defp run(%{run: nil}, sha, kind, mime, store), do: make(sha, kind, mime, store)
  defp run(%{run: f}, sha, kind, mime, store), do: f.(sha, kind, mime, store)
end
