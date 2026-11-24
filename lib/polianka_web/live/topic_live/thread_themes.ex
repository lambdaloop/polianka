defmodule PoliankaWeb.TopicLive.ThreadThemes do
  @moduledoc """
  Automatic broad themes for a topic's Overview. When a topic has more than 10 separate threads (spawn
  chains with no ledger theme), a Haiku side call groups the chains into 4-8 themes by their names and
  tasks. The result (`%{theme name => [chain root session id]}`) is stored per topic in
  `<state_dir>/thread_themes/<topic>.etf` and kept in ETS; ledger `thread` entries still win.
  Regrouping runs again only when the set of chains changed and the last run is 10 minutes old.
  Chains born after the last run stay separate threads until the next run.
  """
  alias Polianka.Subcall
  alias Polianka.Subcall.Untrusted
  alias PoliankaWeb.TopicLive.Threads

  @model "claude-haiku-5-5"
  @min_chains 10
  @debounce_s 600
  @table :polianka_thread_themes

  @system """
  You group the work items of one project into a few broad themes for its overview page.
  Rules:
  - Use 4 to 8 themes. Every item goes into exactly one theme. Prefer fewer, larger themes.
  - Theme names: 2 to 5 plain words naming the area of work (for example "Hub web UI", "Sandbox and access").
  - Answer only with lines of the form `Theme name: 1, 4, 7` using the item numbers. Nothing else.
  """

  @doc "Stored auto themes as `Threads.themes/1` entries: `%{name, ids, match: nil}`."
  def themes(tid) when is_binary(tid) do
    for {nm, ids} <- (stored(tid)["themes"] || %{}), do: %{name: nm, ids: MapSet.new(ids), match: nil}
  end

  def themes(_), do: []

  @doc "The stored record: `%{\"hash\", \"at\", \"themes\"}` (empty map when none)."
  def stored(tid) do
    with :ok <- table() do
      case :ets.lookup(@table, tid) do
        [{_, v}] -> v
        [] ->
          v = from_file(tid)
          :ets.insert_new(@table, {tid, v})
          v
      end
    else
      _ -> from_file(tid)
    end
  end

  @doc """
  The chains that a regroup would sort: `[{root_id, label}]` for threads not covered by a ledger theme.
  """
  def chains(sessions, manager, ledger_themes) do
    Threads.build(sessions, manager, %{}, %{}, ledger_themes)
    |> Enum.reject(& &1.theme)
    |> Enum.map(fn th -> {th.id, label(th)} end)
  end

  defp label(th) do
    root = Enum.find(th.sessions, &(g(&1, :id) == th.id)) || List.last(th.sessions)
    task = root |> g(:task_excerpt) |> to_string() |> String.replace(~r/\s+/, " ") |> String.slice(0, 160)
    String.trim("#{th.name} - #{task}")
  end

  @doc """
  Regroup when needed. `sync: true` runs in the caller (the background warmer); otherwise in
  `Polianka.Tasks`. Returns `:ok`, `:unchanged` or `:skipped`.
  """
  def ensure(tid, sessions, manager, ledger_themes, opts \\ []) do
    with true <- enabled?(), :ok <- table() do
      cs = chains(sessions, manager, ledger_themes)
      old = stored(tid)
      h = hash(cs)
      now = System.system_time(:second)
      dropped = MapSet.new(Enum.flat_map(old["themes"] || %{}, &elem(&1, 1)))
      fresh = Enum.reject(cs, fn {id, _} -> MapSet.member?(dropped, id) end)

      cond do
        length(cs) <= @min_chains and (old["themes"] || %{}) == %{} -> :skipped
        old["hash"] == h -> :unchanged
        fresh == [] -> :unchanged
        now - (old["at"] || 0) < @debounce_s -> :unchanged
        not :ets.insert_new(@table, {{:busy, tid}, true}) -> :unchanged
        true ->
          job = fn ->
            try do
              # keep the earlier grouping for known chains, ask only for the whole set again
              m = group(cs, opts) || old["themes"] || %{}
              save(tid, %{"hash" => h, "at" => System.system_time(:second), "themes" => m})
            after
              :ets.delete(@table, {:busy, tid})
            end
          end

          if opts[:sync], do: job.(), else: Task.Supervisor.start_child(Polianka.Tasks, job)
          :ok
      end
    else
      _ -> :skipped
    end
  rescue
    _ -> :skipped
  end

  @doc "Ask the model to group chains; `%{theme => [root ids]}` or nil."
  def group(cs, deps \\ []) do
    with m when not is_nil(m) <- model(deps),
         input = cs |> Enum.with_index(1) |> Enum.map_join("\n", fn {{_, l}, i} -> "#{i}. #{l}" end),
         req = %{model: m, purpose: "thread_themes", max_tokens: 600, timeout_ms: 60_000,
                 system: @system <> "\n" <> Untrusted.rule(),
                 messages: [Untrusted.wrap(input, source: "thread-list", max: 24_000)]},
         {:ok, %{text: t}} <- Subcall.run(req, Keyword.drop(deps, [:sync])) do
      parse(t, cs)
    else
      _ -> nil
    end
  end

  @doc "Parse `Name: 1, 2` lines into `%{name => [root ids]}`; nil when nothing usable."
  def parse(text, cs) do
    ids = cs |> Enum.with_index(1) |> Map.new(fn {{id, _}, i} -> {i, id} end)

    m =
      text
      |> to_string()
      |> String.split("\n")
      |> Enum.flat_map(fn line ->
        case Regex.run(~r/^\s*[-*]?\s*\**([^:*]{2,60}?)\**\s*:\s*([\d,\s]+)\s*$/, line) do
          [_, nm, nums] ->
            got = for n <- Regex.scan(~r/\d+/, nums), i = String.to_integer(hd(n)), ids[i], do: ids[i]
            if got == [], do: [], else: [{String.trim(nm), got}]
          _ -> []
        end
      end)
      |> Enum.reduce(%{}, fn {nm, got}, acc -> Map.update(acc, nm, got, &(&1 ++ got)) end)

    if map_size(m) >= 2, do: m, else: nil
  end

  defp hash(cs), do: :crypto.hash(:sha256, :erlang.term_to_binary(Enum.sort(Enum.map(cs, &elem(&1, 0))))) |> Base.encode16(case: :lower) |> binary_part(0, 16)

  defp save(tid, v) do
    :ets.insert(@table, {tid, v})
    p = path(tid)
    File.mkdir_p!(Path.dirname(p))
    tmp = p <> ".tmp"
    File.write!(tmp, :erlang.term_to_binary(v))
    File.rename!(tmp, p)
  rescue
    _ -> :ok
  end

  defp from_file(tid) do
    with {:ok, b} <- File.read(path(tid)), %{} = m <- safe_term(b), do: m, else: (_ -> %{})
  end

  defp safe_term(b) do
    :erlang.binary_to_term(b, [:safe])
  rescue
    _ -> nil
  end

  defp path(tid), do: Path.join([Polianka.Adopt.TsTopic.state_dir(), "thread_themes", tid <> ".etf"])

  defp g(m, k) when is_map(m), do: Map.get(m, k) || Map.get(m, to_string(k))
  defp g(_, _), do: nil

  defp enabled? do
    c = Application.get_env(:polianka, :subcall, [])
    Keyword.get(c, :thread_themes, Keyword.get(c, :thread_descs, Keyword.get(c, :thinking_lines, true)))
  end

  defp table do
    if :ets.whereis(@table) == :undefined do
      me = self()

      pid = spawn(fn ->
        try do
          :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
          send(me, {:tt_table, self()})
          Process.sleep(:infinity)
        rescue
          ArgumentError -> send(me, {:tt_table, self()})
        end
      end)

      receive do
        {:tt_table, ^pid} -> :ok
      after
        1000 -> :ok
      end
    end

    if :ets.whereis(@table) == :undefined, do: :error, else: :ok
  end

  defp model(deps) do
    models = Keyword.get_lazy(deps, :models, &Polianka.Subcall.Models.available/0)

    case Enum.find(models, &(&1.id == @model)) || Enum.find(models, &(&1.provider == "anthropic")) do
      nil -> Subcall.pick_triage_model(models, nil)
      %{id: @model} = m -> m
      m -> %{m | id: @model} |> Map.put(:cost, %{input: 0.1, output: 0.5, cache_read: 0.01, cache_write: 0.125})
    end
  end
end
