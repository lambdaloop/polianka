defmodule PoliankaWeb.Read.Models do
  @moduledoc """
  Per-topic model catalog reads behind `PoliankaWeb.Read`.
  """
  alias PoliankaWeb.Read
  alias PoliankaWeb.Read.Nodes

  @models_ttl_ms 60_000
  @cache :polianka_models_cache
  @cache_max 5_000

  defp cget(key) do
    case :ets.lookup(@cache, key) do
      [{_, v}] -> v
      _ -> nil
    end
  rescue
    ArgumentError -> nil
  end

  # bounded: cleared when it grows past the cap (a catalog is refetched on the next picker read)
  defp cput(key, v) do
    if :ets.whereis(@cache) == :undefined, do: ensure_cache()
    if :ets.info(@cache, :size) > @cache_max, do: :ets.delete_all_objects(@cache)
    :ets.insert(@cache, {key, v})
    :ok
  rescue
    ArgumentError -> :ok
  end

  # owned by a supervised Agent under Polianka.Aux, started on first write (fixed child id: no second owner)
  defp ensure_cache do
    spec = %{
      id: __MODULE__.CacheOwner,
      start: {Agent, :start_link, [fn -> :ets.new(@cache, [:named_table, :public, :set, read_concurrency: true]) end]}
    }

    Supervisor.start_child(Polianka.Aux, spec)
    :ok
  end

  @doc """
  Model picker data for `nid`: `%{models: [catalog entry], current: model, thinking: level, effort, error: nil | msg}`.
  The catalog is the session's own `get_available_models` rpc answer (a jcode child: its host; else the root
  registry), cached per session for #{div(@models_ttl_ms, 1000)} s
  (`refresh: true` bypasses the cache). Offline topic or no answer within the timeout: last cached list (or [])
  with `error` set; never fails the whole read.
  """
  @spec models(PoliankaWeb.Read.nid(), PoliankaWeb.Read.opts()) ::
          PoliankaWeb.Read.result(%{
            models: [map],
            current: String.t() | nil,
            thinking: String.t() | nil,
            effort: term,
            error: String.t() | nil
          })
  def models(nid, opts \\ []) do
    t = Read.timeout(opts)

    with {:ok, s} <- Nodes.node(nid, opts) do
      tid = s["topic"]
      # a refresh makes jcode re-discover every provider (about 5 s): it gets a longer wait
      t = if opts[:refresh] == true, do: max(t, 15_000), else: max(t, 5_000)
      {models, err} = catalog(tid, nid, opts[:refresh] == true, t)
      # the row keeps one effort: its thinking (no effort field is ever written)
      {:ok, %{models: models, current: s["model"], thinking: s["thinking"], effort: s["thinking"], error: err}}
    end
  end

  # ---- model catalog (per session, bounded ETS; written at most once a minute per session)

  @doc "J62: the session's runtime pushed a new catalog; the next picker read refetches (marked at most every 5 s)."
  def models_stale(nid) do
    key = {:models_stale, nid}
    now = System.monotonic_time(:millisecond)

    case cget(key) do
      at when is_integer(at) and now - at < 5_000 -> :ok
      _ -> cput(key, now)
    end
  end

  @doc """
  The picker's instant list: the last catalog fetched for `nid` (any age), else the last one fetched for any
  session, with the row's model and thinking. No rpc and no topic call: `{:ok, nil}` when nothing is cached.
  """
  def models_cached(nid) do
    case cget({:models_nid, nid}) || cget(:models_last) do
      {_, models} when is_list(models) and models != [] -> {:ok, %{models: models, error: nil}}
      _ -> {:ok, nil}
    end
  end

  defp catalog(tid, nid, refresh, t) do
    key = {:models, tid, nid}
    now = System.monotonic_time(:millisecond)
    cached = cget(key)
    stale = cget({:models_stale, nid})
    refresh = refresh or (is_integer(stale) and match?({at, _} when at < stale, cached))

    case cached do
      {at, models} when not refresh and now - at < @models_ttl_ms ->
        {models, nil}

      _ ->
        last = if cached, do: elem(cached, 1), else: []

        case PoliankaWeb.Actions.list_models(tid, refresh, t, nid) do
          {:ok, models} ->
            cput(key, {now, models})
            # the picker's instant list (models_cached/1); rewritten only when the catalog changed
            for k <- [{:models_nid, nid}, :models_last],
                not match?({_, ^models}, cget(k)),
                do: cput(k, {now, models})

            {models, nil}

          {:error, :offline_node} ->
            {last, "Topic offline: model switching needs the topic online."}

          {:error, e} ->
            {last, "Could not list models (#{format_err(e)})."}
        end
    end
  end

  defp format_err(e) when is_binary(e), do: e
  defp format_err(e) when is_atom(e), do: Atom.to_string(e)
  defp format_err(e), do: inspect(e)
end
