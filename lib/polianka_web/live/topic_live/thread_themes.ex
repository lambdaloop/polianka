defmodule PoliankaWeb.TopicLive.ThreadThemes do
  @moduledoc """
  Automatic broad themes for a topic's Overview, made and kept by Haiku 5.5 side calls. A chain is a
  spawn chain (a session and the sessions it started or continued); themes group chains. Ledger `thread`
  entries still win. Stored per topic in `<state_dir>/thread_themes/<topic>.etf` (and ETS) as
  `%{"themes" => %{name => [root ids]}, "seen", "new", "labels", "at", "big_at", "hash"}`.

  Rules (`decide/3`):
  - Up to 10 chains: no themes. Past 10: one full grouping into 4-8 themes.
  - A new chain shows at once as its own thread. Placement (at most every 10 min, batched) puts new chains
    into the best existing theme or marks them "new"; 3 chains under the same new name become a theme.
  - A chain never moves on a placement. A theme with more than 12 chains and over 35% of all is split
    (the largest part keeps its name); more than 8 themes or 6+ unplaced chains trigger a full regroup that
    reuses current names. Splits and regroups run at most once per 6 hours.
  - Every change posts one muted note by the topic's manager.
  """
  alias Polianka.Subcall
  alias Polianka.Subcall.Models
  alias Polianka.Subcall.Untrusted
  import PoliankaWeb.Components.Data, only: [g: 2]
  alias PoliankaWeb.TopicLive.Threads

  @min_chains 10
  @debounce_s 600
  @big_debounce_s 21_600
  @max_themes 8
  @unplaced_max 6
  @new_theme_min 3
  @split_min 12
  @split_share 0.35
  @table :polianka_thread_themes

  @system """
  You group the work items of one project into a few broad themes for its overview page.
  Rules:
  - Use 4 to 8 themes. Every item goes into exactly one theme. Prefer fewer, larger themes.
  - Theme names: 2 to 5 plain words naming the area of work (for example "Hub web UI", "Sandbox and access").
  - Answer only with lines of the form `Theme name: 1, 4, 7` using the item numbers. Nothing else.
  """

  @split_system """
  One theme of a project's overview page has grown too big. Split its work items into 2 or 3 narrower themes.
  Rules:
  - Every item goes into exactly one part. Parts should be of useful size, not one tiny part.
  - Part names: 2 to 5 plain words naming the area of work.
  - Answer only with lines of the form `Part name: 1, 4, 7` using the item numbers. Nothing else.
  """

  @place_system """
  You place new work items of a project into the existing broad themes of its overview page.
  Rules:
  - Put each item into the existing theme it fits best. Prefer an existing theme when it is a reasonable fit.
  - Only when no theme fits at all, answer `NEW` followed by a short 2 to 5 word theme name.
  - Answer only with lines of the form `3: Theme name` or `3: NEW Theme name`, one per item number. Nothing else.
  """

  @doc "Stored auto themes as `Threads.themes/1` entries: `%{name, ids, match: nil}`."
  def themes(tid) when is_binary(tid) do
    for {nm, ids} <- stored(tid)["themes"] || %{}, do: %{name: nm, ids: MapSet.new(ids), match: nil}
  end

  def themes(_), do: []

  @doc "The stored record: `%{\"hash\", \"at\", \"themes\"}` (empty map when none)."
  def stored(tid) do
    with :ok <- table() do
      case :ets.lookup(@table, tid) do
        [{_, v}] ->
          v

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
  What to do now for a topic, from its chains `cs`, the stored record `old` and the time `now` (pure):
  `:skip` (small topic), `:none`, `:full` (group everything, reusing names), `{:split, name}`
  or `{:place, fresh}` (place new chains into the existing themes). See the moduledoc for the rules.
  """
  def decide(cs, old, now) do
    ids = Enum.map(cs, &elem(&1, 0))
    live = MapSet.new(ids)
    themes = old["themes"] || %{}
    placed = themes |> Enum.flat_map(&elem(&1, 1)) |> MapSet.new()
    seen = MapSet.new(old["seen"] || [])
    fresh = Enum.reject(cs, fn {id, _} -> MapSet.member?(placed, id) or MapSet.member?(seen, id) end)
    unplaced = Enum.count(ids, &(MapSet.member?(seen, &1) and not MapSet.member?(placed, &1)))
    big_ok = now - (old["big_at"] || 0) >= @big_debounce_s
    big = if big_ok, do: split_candidate(themes, live, length(ids))

    cond do
      themes == %{} and length(cs) <= @min_chains -> :skip
      themes == %{} and now - (old["at"] || 0) < @debounce_s -> :none
      themes == %{} -> :full
      big_ok and (map_size(themes) > @max_themes or unplaced >= @unplaced_max) -> :full
      big -> {:split, big}
      fresh != [] and now - (old["at"] || 0) >= @debounce_s -> {:place, fresh}
      true -> :none
    end
  end

  defp split_candidate(themes, live, total) do
    themes
    |> Enum.map(fn {nm, ids} -> {nm, Enum.count(ids, &MapSet.member?(live, &1))} end)
    |> Enum.filter(fn {_, n} -> n > @split_min and n > @split_share * total end)
    |> Enum.max_by(&elem(&1, 1), fn -> nil end)
    |> case do
      {nm, _} -> nm
      nil -> nil
    end
  end

  @doc """
  Update the grouping when the rules say so. `sync: true` runs in the caller (the background warmer);
  otherwise in `Polianka.Tasks`. Each change posts one muted note by the topic's manager (`post:` overrides
  `HostDeps.post/2`). Returns the decision (`:skip`, `:none`, `:full`, `{:split, n}`, `{:place, fresh}`).
  """
  def ensure(tid, sessions, manager, ledger_themes, opts \\ []) do
    with true <- is_function(opts[:ask]) or enabled?(), :ok <- table() do
      cs = chains(sessions, manager, ledger_themes)
      old = stored(tid)
      d = decide(cs, old, opts[:now] || System.system_time(:second))

      cond do
        d in [:skip, :none] ->
          d

        not :ets.insert_new(@table, {{:busy, tid}, true}) ->
          :none

        true ->
          job = fn ->
            try do
              case run(d, cs, old, opts) do
                {rec, line} ->
                  save(tid, Map.put(rec, "hash", hash(cs)), opts)
                  if line, do: post(tid, manager, line, opts)

                _ ->
                  save(tid, Map.put(old, "at", System.system_time(:second)), opts)
              end
            after
              :ets.delete(@table, {:busy, tid})
            end
          end

          if opts[:sync], do: job.(), else: Task.Supervisor.start_child(Polianka.Tasks, job)
          d
      end
    else
      _ -> :skip
    end
  rescue
    _ -> :skip
  end

  @doc "Run a decision: `{new record, note line | nil}`, or nil when the model gave nothing usable."
  def run(d, cs, old, deps \\ [])

  def run(:full, cs, old, deps) do
    names = Map.keys(old["themes"] || %{})

    with %{} = m <- group(cs, Keyword.put(deps, :names, names)) do
      now = System.system_time(:second)
      line = "Threads regrouped into #{map_size(m)} themes: #{m |> Map.keys() |> Enum.sort() |> Enum.join(", ")}"
      line = if names == [], do: line, else: line <> " (was #{length(names)})"
      {%{"themes" => m, "seen" => [], "new" => %{}, "labels" => Map.new(cs), "at" => now, "big_at" => now}, line}
    end
  end

  def run({:split, nm}, cs, old, deps), do: run_split(nm, cs, old, deps)
  def run({:place, fresh}, cs, old, deps), do: run_place(fresh, cs, old, deps)

  defp run_split(nm, cs, old, deps) do
    themes = old["themes"]
    mine = MapSet.new(themes[nm] || [])
    sub = Enum.filter(cs, &MapSet.member?(mine, elem(&1, 0)))

    with %{} = parts when map_size(parts) >= 2 <- split(nm, sub, deps) do
      {big, _} = Enum.max_by(parts, fn {_, ids} -> length(ids) end)
      parts = parts |> Map.delete(big) |> Map.put(nm, parts[big]) |> Map.drop(Map.keys(themes) -- [nm])
      kept = Enum.flat_map(parts, &elem(&1, 1)) |> MapSet.new()
      left = Enum.reject(themes[nm], &MapSet.member?(kept, &1))
      parts = Map.update!(parts, nm, &(&1 ++ left))
      now = System.system_time(:second)
      others = parts |> Map.keys() |> Kernel.--([nm]) |> Enum.sort()

      {old
       |> Map.put("themes", themes |> Map.delete(nm) |> Map.merge(parts))
       |> Map.merge(%{"at" => now, "big_at" => now}), "Threads: split #{nm} into #{Enum.join([nm | others], ", ")}"}
    end
  end

  defp run_place(fresh, cs, old, deps) do
    themes = old["themes"] || %{}

    with %{} = got <- place(fresh, themes, Map.merge(old["labels"] || %{}, Map.new(cs)), deps) do
      {joined, newn} = Enum.split_with(got, fn {_, {k, _}} -> k == :theme end)
      themes = Enum.reduce(joined, themes, fn {id, {:theme, nm}}, acc -> Map.update(acc, nm, [id], &(&1 ++ [id])) end)

      pend =
        Enum.reduce(newn, old["new"] || %{}, fn {id, {:new, nm}}, acc ->
          Map.update(acc, nm, [id], &Enum.uniq(&1 ++ [id]))
        end)

      {promote, pend} = Enum.split_with(pend, fn {_, ids} -> length(ids) >= @new_theme_min end)
      themes = Enum.reduce(promote, themes, fn {nm, ids}, acc -> Map.update(acc, nm, ids, &(&1 ++ ids)) end)
      placed = themes |> Enum.flat_map(&elem(&1, 1)) |> MapSet.new()
      seen = Enum.uniq((old["seen"] || []) ++ Enum.map(fresh, &elem(&1, 0))) |> Enum.reject(&MapSet.member?(placed, &1))
      labels = Map.merge(old["labels"] || %{}, Map.new(fresh))

      rec =
        Map.merge(old, %{
          "themes" => themes,
          "new" => Map.new(pend),
          "seen" => seen,
          "labels" => labels,
          "at" => System.system_time(:second)
        })

      up = promote |> Enum.flat_map(&elem(&1, 1)) |> MapSet.new()
      {rec, place_line(joined, promote, Enum.count(newn, fn {id, _} -> not MapSet.member?(up, id) end))}
    end
  end

  defp place_line(joined, promote, alone) do
    by = joined |> Enum.frequencies_by(fn {_, {:theme, nm}} -> nm end) |> Enum.sort_by(&(-elem(&1, 1)))

    parts =
      if(by == [],
        do: [],
        else: [
          "#{plural(length(joined), "new session")} joined " <>
            Enum.map_join(by, ", ", fn {nm, n} -> "#{nm} (#{n})" end)
        ]
      ) ++
        Enum.map(promote, fn {nm, ids} -> "new theme #{nm} (#{length(ids)})" end) ++
        if alone > 0,
          do: [
            "#{plural(alone, "new session")} stay#{if alone == 1, do: "s"} on #{if alone == 1, do: "its", else: "their"} own"
          ],
          else: []

    if parts != [], do: "Threads: " <> Enum.join(parts, "; ")
  end

  defp plural(1, w), do: "1 #{w}"
  defp plural(n, w), do: "#{n} #{w}s"

  defp post(tid, manager, line, opts) do
    f = opts[:post] || (&Polianka.Edge.Runtime.HostDeps.post/2)

    if is_binary(manager),
      do: f.(%{"takeaway" => String.slice(line, 0, 200), "level" => "fyi", "topic" => tid}, manager)
  rescue
    _ -> :ok
  end

  @doc "Ask the model to group chains (`names:` = current theme names to reuse); `%{theme => [root ids]}` or nil."
  def group(cs, deps \\ []) do
    names = deps[:names] || []

    hint =
      if names == [],
        do: "",
        else: "\nCurrent theme names (reuse them where they still fit): #{Enum.join(names, "; ")}\n"

    ask(@system <> hint, numbered(cs), 600, deps, &parse(&1, cs))
  end

  @doc "Split one theme's chains into 2-3 parts: `%{part name => [root ids]}` or nil."
  def split(nm, sub, deps \\ []) do
    sys = @split_system <> "\nThe theme to split is called: #{nm}. Give its largest part this same name.\n"
    ask(sys, numbered(sub), 400, deps, &parse(&1, sub))
  end

  @doc "Place new chains into existing themes: `%{root id => {:theme, name} | {:new, name}}` or nil."
  def place(fresh, themes, labels, deps \\ []) do
    ex =
      themes
      |> Enum.sort()
      |> Enum.map_join("\n", fn {nm, ids} ->
        eg =
          ids
          |> Enum.map(&labels[&1])
          |> Enum.reject(&is_nil/1)
          |> Enum.take(-3)
          |> Enum.map_join("; ", &String.slice(&1, 0, 80))

        "- #{nm}#{if eg != "", do: " (e.g. " <> eg <> ")"}"
      end)

    sys = @place_system <> "\nExisting themes:\n" <> ex <> "\n"
    ask(sys, numbered(fresh), 400, deps, &parse_place(&1, fresh, Map.keys(themes)))
  end

  @doc "Parse `3: Theme name` / `3: NEW Name` lines into `%{root id => {:theme | :new, name}}`; nil when empty."
  def parse_place(text, fresh, names) do
    ids = fresh |> Enum.with_index(1) |> Map.new(fn {{id, _}, i} -> {i, id} end)
    lower = Map.new(names, &{String.downcase(String.trim(&1)), &1})

    m =
      for line <- String.split(to_string(text), "\n"),
          [_, n, nm] <- [Regex.run(~r/^\s*[-*]?\s*(\d+)\s*[:.)-]\s*\**(.{2,60}?)\**\s*$/u, line)],
          id = ids[String.to_integer(n)],
          into: %{} do
        nm = String.trim(nm)

        case {Regex.run(~r/^NEW\b[:\s-]*(.+)$/i, nm), lower[String.downcase(nm)]} do
          {[_, x], _} -> {id, {:new, String.trim(x)}}
          {_, ex} when is_binary(ex) -> {id, {:theme, ex}}
          _ -> {id, {:new, nm}}
        end
      end

    if m == %{}, do: nil, else: m
  end

  defp numbered(cs), do: cs |> Enum.with_index(1) |> Enum.map_join("\n", fn {{_, l}, i} -> "#{i}. #{l}" end)

  defp ask(system, input, max_tokens, deps, parse) do
    # `ask:` (tests) answers in place of the model
    if f = deps[:ask],
      do: with(t when is_binary(t) <- f.(system, input), do: parse.(t)),
      else: ask_model(system, input, max_tokens, deps, parse)
  end

  defp ask_model(system, input, max_tokens, deps, parse) do
    with m when not is_nil(m) <- model(deps),
         req = %{
           model: m,
           purpose: "thread_themes",
           max_tokens: max_tokens,
           timeout_ms: 60_000,
           system: system <> "\n" <> Untrusted.rule(),
           messages: [Untrusted.wrap(input, source: "thread-list", max: 24_000)]
         },
         {:ok, %{text: t}} <- Subcall.run(req, Keyword.drop(deps, [:sync, :names, :now, :post, :ask, :persist])) do
      parse.(t)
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

          _ ->
            []
        end
      end)
      |> Enum.reduce(%{}, fn {nm, got}, acc -> Map.update(acc, nm, got, &(&1 ++ got)) end)

    if map_size(m) >= 2, do: m, else: nil
  end

  defp hash(cs),
    do:
      :crypto.hash(:sha256, :erlang.term_to_binary(Enum.sort(Enum.map(cs, &elem(&1, 0)))))
      |> Base.encode16(case: :lower)
      |> binary_part(0, 16)

  # `persist: false` (tests) keeps the record in ETS only
  defp save(tid, v, opts) do
    :ets.insert(@table, {tid, v})
    if opts[:persist] != false, do: write_file(tid, v)
  end

  defp write_file(tid, v) do
    p = path(tid)
    File.mkdir_p!(Path.dirname(p))
    Polianka.Persist.put_bytes!(:thread_themes, p, :erlang.term_to_binary(v))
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

  defp path(tid), do: Path.join([Polianka.Paths.state_dir(), "thread_themes", tid <> ".etf"])

  defp enabled? do
    c = Polianka.Config.get(:subcall)
    Keyword.get(c, :thread_themes, Keyword.get(c, :thread_descs, Keyword.get(c, :thinking_lines, true)))
  end

  defp table do
    if :ets.whereis(@table) == :undefined do
      me = self()

      pid =
        spawn(fn ->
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
    deps |> Keyword.get_lazy(:models, &Models.available/0) |> Models.thread_model()
  end
end
