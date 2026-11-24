defmodule PoliankaWeb.TopicLive.ThreadDesc do
  @moduledoc """
  A 2-3 sentence description of each Overview thread, written by a cheap Haiku side call through
  `Polianka.Subcall` (the same path as thinking-line summaries) from the thread's session names and claims.

  Stored per topic in `<state_dir>/thread_desc/<topic>.json` as `%{name => %{hash, text, at}}`. The page
  shows the stored text (even when slightly stale) and never waits: `ensure/3` starts a regeneration in
  `Polianka.Tasks` only when the thread's content hash changed and the last write is older than the
  debounce window, then sends `{:thread_desc, name, text}` to the page.
  """
  alias Polianka.Subcall
  alias Polianka.Subcall.Untrusted

  @model "claude-haiku-5-5"
  @debounce_s 600
  @table :polianka_thread_desc

  @system """
  You write the short description shown under a work thread's title on a project overview page.
  The thread groups several AI agent sessions and the findings (claims) they posted.
  Rules:
  - 2 or 3 plain sentences, at most 60 words in total. No lists, no headings, no quotes.
  - Say what the thread is about and where it stands now: what was found or changed, what is still open.
  - Keep specifics: numbers, file or feature names. Never invent facts that are not in the input.
  - Do not mention sessions, agents, claims or ids.
  Answer in exactly this form:
  TITLE: <2 to 5 words naming what the thread is about right now, no quotes, no final period>
  <the description>
  If a current title is given, keep it unless the thread's focus has clearly moved on.
  """

  @doc "Content hash of a thread: its session names and claim texts."
  def hash(th) do
    names = (th[:sessions] || []) |> Enum.map(&to_string(g(&1, :name) || g(&1, :id))) |> Enum.sort()
    cls = (th[:claims] || []) |> Enum.map(&claim_text/1) |> Enum.sort()
    :crypto.hash(:sha256, :erlang.term_to_binary({th[:name], names, cls})) |> Base.encode16(case: :lower) |> binary_part(0, 16)
  end

  @doc "Stored descriptions for a topic: `%{name => %{\"hash\", \"text\", \"at\"}}`."
  def stored(tid) do
    case table() do
      :ok ->
        if :ets.insert_new(@table, {{:loaded, tid}, true}) do
          for {k, v} <- from_file(tid), is_map(v), do: :ets.insert_new(@table, {{:desc, tid, k}, v})
        end

        :ets.match_object(@table, {{:desc, tid, :_}, :_}) |> Map.new(fn {{:desc, _, k}, v} -> {k, v} end)

      _ -> from_file(tid)
    end
  end

  defp from_file(tid) do
    with {:ok, b} <- File.read(path(tid)), %{} = m <- safe_term(b) do
      m
    else
      _ -> %{}
    end
  end

  defp safe_term(b) do
    :erlang.binary_to_term(b, [:safe])
  rescue
    _ -> nil
  end

  @doc "The last overview built for a topic in this node, for a stable first paint (nil if none)."
  def cached_ov(tid) do
    with :ok <- table(), [{_, ov}] <- :ets.lookup(@table, {:ov, tid}), do: ov, else: (_ -> nil)
  end

  @doc "Remember the overview built for a topic."
  def put_ov(tid, ov) when is_binary(tid) and is_map(ov) do
    with :ok <- table(), do: :ets.insert(@table, {{:ov, tid}, ov})
    :ok
  end

  def put_ov(_, _), do: :ok

  @doc "Keep descriptions a view already showed when the new overview lacks them (never flip back to the claim)."
  def keep_shown(%{threads: new} = ov, %{threads: old}) when is_list(new) and is_list(old) do
    seen = Map.new(old, &{to_string(&1[:name]), &1})

    keep = fn th ->
      o = seen[to_string(th[:name])] || %{}
      th = if th[:desc], do: th, else: Map.put(th, :desc, o[:desc])
      if th[:title], do: th, else: Map.put(th, :title, o[:title])
    end

    %{ov | threads: Enum.map(new, keep)}
  end

  def keep_shown(ov, _), do: ov

  @doc "Attach `:desc` and `:title` (stored text or nil) to each thread."
  def attach(ths, tid) when is_list(ths) do
    m = stored(tid)
    Enum.map(ths, fn th ->
      e = m[to_string(th[:name])] || %{}
      th |> Map.put(:desc, e["text"]) |> Map.put(:title, e["title"])
    end)
  end

  def attach(ths, _), do: ths

  @doc "Start regenerations for threads whose content changed (debounced). Returns :ok at once."
  def ensure(tid, ths, pid \\ self(), opts \\ [])

  def ensure(tid, ths, pid, opts) when is_binary(tid) and is_list(ths) do
    with true <- enabled?(), sup when is_pid(sup) <- Process.whereis(Polianka.Tasks), :ok <- table() do
      m = stored(tid)
      now = System.system_time(:second)

      for th <- ths, (th[:sessions] || []) != [] do
        name = to_string(th[:name])
        h = hash(th)
        old = m[name] || %{}

        if old["hash"] != h and now - (old["at"] || 0) >= @debounce_s and :ets.insert_new(@table, {{tid, name}, h}) do
          job = fn ->
            try do
              case describe_both(th, Keyword.take(opts, [:models, :run]) ++ [current: old["title"]]) do
                {title, t} ->
                  save(tid, name, %{"hash" => h, "text" => t, "title" => title, "at" => System.system_time(:second)})
                  send(pid, {:thread_desc, name, t, title})

                _ -> save(tid, name, Map.put(old, "at", System.system_time(:second)))
              end
            after
              :ets.delete(@table, {tid, name})
            end
          end

          if opts[:sync], do: job.(), else: Task.Supervisor.start_child(Polianka.Tasks, job)
        end
      end

      :ok
    else
      _ -> :ok
    end
  end

  def ensure(_, _, _, _), do: :ok

  @doc "Ask the model for a description; nil when no model or the call failed."
  def describe(th, deps \\ []) do
    case describe_both(th, deps) do
      {_title, t} -> t
      _ -> nil
    end
  end

  @doc "Ask the model for `{title | nil, description}`; nil when no model or the call failed."
  def describe_both(th, deps \\ []) do
    case model(deps) do
      nil ->
        nil

      m ->
        req = %{model: m, purpose: "thread_desc", max_tokens: 200, timeout_ms: 30_000,
                system: @system <> "\n" <> Untrusted.rule(),
                messages: [Untrusted.wrap(input(th) <> current(deps[:current]), source: "thread-content", max: 8000)]}

        case Subcall.run(req, Keyword.delete(deps, :current)) do
          {:ok, %{text: t}} -> parse_out(t)
          _ -> nil
        end
    end
  end

  defp current(t) when is_binary(t) and t != "", do: "\nCurrent title: " <> t
  defp current(_), do: ""

  @doc "Split the model answer into `{title | nil, description}` (nil when empty)."
  def parse_out(t) do
    case t |> to_string() |> String.trim() |> String.split("\n", parts: 2) do
      [first, rest] ->
        case Regex.run(~r/\ATITLE:\s*(.+)\z/i, String.trim(first)) do
          [_, title] -> with d when is_binary(d) <- clean(rest), do: {clean_title(title), d}
          _ -> with d when is_binary(d) <- clean(t), do: {nil, d}
        end

      _ ->
        with d when is_binary(d) <- clean(t), do: {nil, d}
    end
  end

  defp clean_title(t) do
    s = t |> String.replace(~r/\s+/, " ") |> String.trim() |> String.trim("\"") |> String.trim_trailing(".")
    if s == "" or String.length(s) > 60, do: nil, else: s
  end

  @doc "The model input: thread name, session names and claims."
  def input(th) do
    ss = (th[:sessions] || []) |> Enum.map_join("\n", &("- " <> to_string(g(&1, :name) || g(&1, :id)) <> " (" <> to_string(g(&1, :status)) <> ")"))
    cs = (th[:claims] || []) |> Enum.take(25) |> Enum.map_join("\n", &("- " <> String.slice(claim_text(&1), 0, 240)))
    "Thread: #{th[:name]}\nSessions:\n#{ss}\nFindings:\n#{if cs == "", do: "(none yet)", else: cs}"
  end

  defp clean(t) do
    s = t |> to_string() |> String.replace(~r/\s+/, " ") |> String.trim() |> String.trim("\"")
    if s == "", do: nil, else: s
  end

  # ETS is the source of truth; the file is rewritten whole under a per-topic lock, so parallel
  # regenerations never drop each other's text (that lost update made rows flip back to the claim).
  defp save(tid, name, v) do
    _ = stored(tid)
    :ets.insert(@table, {{:desc, tid, name}, v})

    :global.trans({{__MODULE__, tid}, self()}, fn ->
      p = path(tid)
      File.mkdir_p!(Path.dirname(p))
      tmp = p <> ".tmp"
      File.write!(tmp, :erlang.term_to_binary(stored(tid)))
      File.rename!(tmp, p)
    end)
  rescue
    _ -> :ok
  end

  defp path(tid), do: Path.join([Polianka.Adopt.TsTopic.state_dir(), "thread_desc", tid <> ".etf"])

  # A claim row of the overview is `%{takeaway, cl: %{title}}`; plain `%{text}` maps are kept for callers and tests.
  defp claim_text(c) do
    to_string(g(c, :takeaway) || (is_map(c) && is_map(g(c, :cl)) && g(g(c, :cl), :title)) || g(c, :text) || "")
  end

  defp g(m, k) when is_map(m), do: Map.get(m, k) || Map.get(m, to_string(k))
  defp g(_, _), do: nil

  defp enabled? do
    c = Application.get_env(:polianka, :subcall, [])
    Keyword.get(c, :thread_descs, Keyword.get(c, :thinking_lines, true))
  end

  defp table do
    if :ets.whereis(@table) == :undefined do
      me = self()

      pid = spawn(fn ->
        try do
          :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
          send(me, {:td_table, self()})
          Process.sleep(:infinity)
        rescue
          ArgumentError -> send(me, {:td_table, self()})
        end
      end)

      receive do
        {:td_table, ^pid} -> :ok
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
