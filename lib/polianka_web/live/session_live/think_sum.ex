defmodule PoliankaWeb.SessionLive.ThinkSum do
  @moduledoc """
  One-line summaries of thinking blocks (spec §2.6): a cheap Haiku side call through `Polianka.Subcall`,
  the block wrapped as untrusted data. Subject first, ≤ 80 chars, specifics kept, hedges kept.

  Cached in ETS by block hash, so each block is summarized once per node. `line/1` reads the cache;
  `ensure/3` starts the call in `Polianka.Tasks` and sends `{:think_sum, id, line}` to the page when it
  lands. Until then (and when no model is available or the call fails) the page shows `first_sentence/1`.
  Retry ≤ 3 when the answer runs over 80 chars, then cut at a word with "…".
  """
  import PoliankaWeb.Components.Data, only: [g: 2]
  alias Polianka.Subcall
  alias Polianka.Subcall.Models
  alias Polianka.Subcall.Untrusted

  @doc "Start a summary for each thinking entry that has none cached."
  def ensure_all(entries) do
    for e <- entries, to_string(g(e, :kind)) == "thinking" do
      text = to_string(g(g(e, :body) || %{}, :text) || g(e, :text) || "")
      if line(text) == nil, do: ensure(text, dom_key(text))
    end

    :ok
  end

  @table :polianka_think_sum
  @max 80
  @tries 3
  @cap 20_000

  @system """
  You write the one-line label for an AI agent's private reasoning step, shown in a chat log.
  Rules:
  - Put the subject first: the file, function, value or decision the step is about.
  - At most 80 characters. One line, no quotes, no trailing period.
  - Keep specifics: names, numbers, ids, paths.
  - Never start with "Checking", "I'm", "I", "Let me", "The agent" or "Thinking".
  - Keep the agent's hedges: if it says may, might or probably, keep that word. Never state a hunch as fact.
  - Answer with the line only.
  Examples:
  Step: "Let me look at the parser. I think the date column is read as a string, which probably breaks the sort."
  Line: Date column probably parsed as string, breaking the sort
  Step: "Now I'll bump the batch size to 64 and rerun the training job on the A100 queue."
  Line: Batch size 64, rerun training on A100 queue
  Step: "The API returns 401 only when the token has expired; I might need to refresh it before each call."
  Line: 401 only on expired token; may need refresh before each call
  """

  @doc "The cached summary of `text`, or nil."
  def line(text) when is_binary(text) do
    case :ets.lookup(@table, key(text)) do
      [{_, l}] when is_binary(l) -> l
      _ -> nil
    end
  rescue
    ArgumentError -> nil
  end

  def line(_), do: nil

  @doc "Start a summary for `text` unless cached or in flight; `{:think_sum, id, line}` goes to `pid`."
  def ensure(text, id, pid \\ self())

  def ensure(text, id, pid) when is_binary(text) and text != "" do
    with true <- enabled?(),
         sup when is_pid(sup) <- Process.whereis(Polianka.Tasks),
         :ok <- table(),
         true <- :ets.insert_new(@table, {key(text), :pending}) do
      if :ets.info(@table, :size) > @cap, do: :ets.delete_all_objects(@table)

      Task.Supervisor.start_child(Polianka.Tasks, fn ->
        case summarize(text) do
          l when is_binary(l) ->
            :ets.insert(@table, {key(text), l})
            send(pid, {:think_sum, id, l})

          _ ->
            :ets.insert(@table, {key(text), :failed})
        end
      end)

      :ok
    else
      _ -> :ok
    end
  end

  def ensure(_, _, _), do: :ok

  @doc "Ask the model; the line, or nil when no model or every call failed. Deps go to `Subcall.run/2`."
  def summarize(text0, deps \\ []) do
    text = text0 |> to_string() |> Polianka.ContextRef.strip()

    case model(deps) do
      nil ->
        nil

      m ->
        req = %{
          model: m,
          purpose: "thinking_line",
          max_tokens: 60,
          timeout_ms: 15_000,
          system: @system <> "\n" <> Untrusted.rule(),
          messages: [Untrusted.wrap(text, source: "agent-thinking", max: 6000)]
        }

        attempt(req, deps, @tries, nil)
    end
  end

  defp attempt(_req, _deps, 0, last), do: last && clip(last)

  defp attempt(req, deps, n, last) do
    case Subcall.run(req, deps) do
      {:ok, %{text: t}} ->
        l = clean(t)

        cond do
          l == "" -> attempt(req, deps, n - 1, last)
          String.length(l) <= @max -> l
          true -> attempt(req, deps, n - 1, l)
        end

      {:error, %{code: :no_model}} ->
        nil

      _ ->
        attempt(req, deps, n - 1, last)
    end
  end

  defp clean(t),
    do:
      t
      |> to_string()
      |> Polianka.ContextRef.strip()
      |> String.split("\n", trim: true)
      |> List.first("")
      |> String.trim()
      |> String.trim("\"")
      |> String.trim_trailing(".")

  @doc "Fallback line: the block's first sentence, cut at a word to ≤ 80 chars."
  def first_sentence(text) do
    t =
      text
      |> to_string()
      |> Polianka.ContextRef.strip()
      |> String.replace(~r/\s+/, " ")
      |> String.trim()

    s =
      case Regex.run(~r/^(.+?[.!?])(\s|$)/, t) do
        [_, s, _] -> s
        _ -> t
      end

    clip(String.trim_trailing(s, "."))
  end

  @doc "Cut at a word boundary so the result is ≤ 80 chars, with … when cut."
  def clip(s) do
    if String.length(s) <= @max do
      s
    else
      head = String.slice(s, 0, @max - 1)

      cut =
        case Regex.run(~r/^(.*\S)\s/u, head) do
          [_, h] when byte_size(h) > 20 -> h
          _ -> head
        end

      String.trim_trailing(cut, ",;:") <> "…"
    end
  end

  defp key(text), do: :crypto.hash(:sha256, text)

  @doc "Short hex key of a block, for the page to find its summary row."
  def dom_key(text), do: text |> key() |> binary_part(0, 8) |> Base.encode16(case: :lower)

  @doc "What a row shows now: the cached summary, else the first sentence."
  def shown(text), do: (line(text) || first_sentence(text)) |> Polianka.ContextRef.strip()

  defp enabled?, do: Keyword.get(Polianka.Config.get(:subcall), :thinking_lines, true)

  # the table belongs to a small unlinked process, so it outlives the page that made it
  defp table do
    if :ets.whereis(@table) == :undefined do
      me = self()

      pid =
        spawn(fn ->
          try do
            :ets.new(@table, [:named_table, :public, :set, read_concurrency: true, write_concurrency: true])
            send(me, {:think_sum_table, self()})
            Process.sleep(:infinity)
          rescue
            ArgumentError -> send(me, {:think_sum_table, self()})
          end
        end)

      receive do
        {:think_sum_table, ^pid} -> :ok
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
