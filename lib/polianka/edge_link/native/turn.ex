defmodule Polianka.EdgeLink.Native.Turn do
  @moduledoc """
  Per-session turn accumulator the edge keeps (pure). `observe/3` takes every jcode frame;
  `finish/3` at a turn end returns the summary to attach to the durable turn event as `"turn"`
  (read by `Polianka.EdgeLink.Native.protocol_events/1`) and resets for the next turn.
  Mirrors TS root.ts: tools_used (sorted names), duration_s, cost_delta_usd, last text, error.
  """
  alias Polianka.EdgeLink.Native.Cost

  defstruct active: false,
            started_ms: nil,
            tools: MapSet.new(),
            error: nil,
            last_text: nil,
            cost: %Cost{},
            cost_at_start: 0.0,
            tokens_at_start: 0,
            model: nil,
            provider: nil,
            usage: nil

  @type t :: %__MODULE__{
          active: boolean(),
          started_ms: integer() | nil,
          tools: MapSet.t(),
          error: term(),
          last_text: String.t() | nil,
          cost: Cost.t(),
          cost_at_start: float(),
          tokens_at_start: non_neg_integer(),
          model: String.t() | nil,
          provider: String.t() | nil,
          usage: map() | nil
        }

  def new(opts \\ []), do: %__MODULE__{model: opts[:model], provider: opts[:provider]}

  def set_model(%__MODULE__{} = t, model, provider \\ nil), do: %{t | model: model, provider: provider}

  def observe(t, ev, now_ms \\ System.monotonic_time(:millisecond))

  def observe(%__MODULE__{} = t, %{"ev" => kind} = ev, now) do
    t =
      if not t.active and kind in ~w(user message_accepted tool_start text_delta token_usage session_status),
        do: start(t, now),
        else: t

    case kind do
      k when k in ~w(tool_start tool_done tool_call) ->
        if is_binary(ev["name"]), do: %{t | tools: MapSet.put(t.tools, ev["name"])}, else: t

      "token_usage" ->
        model = ev["model"] || t.model

        if model,
          do: add_usage(%{t | cost: Cost.observe(t.cost, ev, ev["provider"] || t.provider, model)}, t.cost),
          else: t

      # a refused request ("Already processing a message") is not the running turn's error
      # nor is the daemon refusing a late tool_result (a callback that outlived jcode's 120 s
      # timeout, e.g. across a hot-load): the agent already got the timeout as the tool's error
      "error" ->
        if t.active and not request_error?(ev), do: %{t | error: reason_text(ev, "error frame")}, else: t

      "text_done" ->
        if is_binary(ev["text"]) and ev["text"] != "", do: %{t | last_text: ev["text"]}, else: t

      _ ->
        t
    end
  end

  def observe(t, _, _), do: t

  # usage of the calls since the last text_done (tool-only steps roll into the next one), for the
  # assistant_text entry: input / cache_read / cache_write let the web show the cache hit rate (TS e44ad9d)
  defp add_usage(%__MODULE__{cost: %Cost{last: l} = c} = t, %Cost{last: l0} = c0) when l != l0 do
    same =
      l0 != nil and l0.key == l.key and l0.input == l.input and l0.cache_read == l.cache_read and
        l0.cache_write == l.cache_write

    d =
      if same,
        do: %{input: 0, cache_read: 0, cache_write: 0, output: l.output - l0.output},
        else: %{input: l.input, cache_read: l.cache_read, cache_write: l.cache_write, output: l.output}

    u =
      t.usage ||
        %{"input" => 0, "cache_read" => 0, "cache_write" => 0, "output" => 0, "total_tokens" => 0, "cost_usd" => 0.0}

    u = %{
      u
      | "input" => u["input"] + d.input,
        "cache_read" => u["cache_read"] + d.cache_read,
        "cache_write" => u["cache_write"] + d.cache_write,
        "output" => u["output"] + d.output,
        "total_tokens" => u["total_tokens"] + d.input + d.cache_read + d.cache_write + d.output,
        "cost_usd" => u["cost_usd"] + (c.total - c0.total)
    }

    %{t | usage: u}
  end

  defp add_usage(t, _), do: t

  @doc "`{usage | nil, t}`: the usage gathered since the last call (put on the text_done that closes the step)."
  def take_usage(%__MODULE__{usage: nil} = t), do: {nil, t}
  def take_usage(%__MODULE__{usage: u} = t), do: {Map.update!(u, "cost_usd", &Cost.r6/1), %{t | usage: nil}}

  @doc """
  Context usage now (TS jcodeContextUsage): `%{"tokens", "context_window", "percent"}` from the last
  token_usage (input + cache read + cache write), nil before any usage.
  """
  def context(%__MODULE__{cost: %Cost{last: %{input: i, cache_read: r, cache_write: w}}} = t) when i + r + w > 0 do
    tok = i + r + w
    win = context_window(t.model)
    %{"tokens" => tok, "context_window" => win, "percent" => win && Float.round(tok / win * 100, 1)}
  end

  def context(_), do: nil

  @doc """
  Mid-turn context usage to publish, or nil (pure). `last` is `{tokens, level, at_ms}` of the last
  published reading (nil: none yet). Publishes the first reading, a crossing of the 80 / 95 % warning
  levels at once, else a change of >= 1000 tokens at most every 15 s. Returns `{context, last}`.
  """
  def context_due(t, last, now_ms) do
    case context(t) do
      nil ->
        nil

      %{"tokens" => tok, "percent" => pct} = c ->
        lvl =
          cond do
            is_number(pct) and pct >= 95 -> 2
            is_number(pct) and pct >= 80 -> 1
            true -> 0
          end

        due =
          case last do
            {ltok, llvl, at} -> lvl != llvl or (abs(tok - ltok) >= 1000 and now_ms - at >= 15_000)
            _ -> true
          end

        if due, do: {c, {tok, lvl, now_ms}}
    end
  end

  @doc "A model's context window (TS jcodeContextWindow); nil when unknown (a wrong denominator is worse than none)."
  def context_window(id) do
    m = id |> to_string() |> String.downcase() |> String.replace(~r{^[^/]*/}, "")

    cond do
      m == "" -> nil
      String.starts_with?(m, "claude") -> claude_window(m)
      true -> other_window(m)
    end
  end

  defp claude_window(m) do
    case Regex.run(~r/(opus|sonnet|haiku|fable)[-_ ]?(\d+)(?:[-_.](\d+))?/, m) do
      nil ->
        200_000

      [_, fam, a | rest] ->
        b =
          case rest do
            [x] when byte_size(x) <= 2 -> String.to_integer(x)
            _ -> 0
          end

        claude_by_version(fam, String.to_integer(a) * 100 + b, m)
    end
  end

  defp claude_by_version("haiku", ver, _m) when ver < 500, do: 200_000
  defp claude_by_version(_fam, ver, _m) when ver >= 407, do: 1_000_000
  defp claude_by_version(_fam, 406, m), do: if(String.contains?(m, "[1m]"), do: 1_048_576, else: 200_000)
  defp claude_by_version(_fam, _ver, _m), do: 200_000

  defp other_window(m) do
    cond do
      Regex.match?(~r/^gpt-5\.3-codex-spark|^gpt-5(\.\d)?-chat/, m) -> 128_000
      Regex.match?(~r/^gpt-5\.([4-9]|\d\d)|^gpt-([6-9]|\d\d)/, m) -> 1_000_000
      String.starts_with?(m, "gpt-5") -> 272_000
      Regex.match?(~r/^gemini-(2\.0-flash|2\.5|3)/, m) -> 1_000_000
      Regex.match?(~r/glm-?(5[.p]?[23])/, m) -> 1_000_000
      String.contains?(m, "glm") -> 200_000
      true -> nil
    end
  end

  defp start(t, now),
    do: %{
      t
      | active: true,
        started_ms: now,
        tools: MapSet.new(),
        error: nil,
        last_text: nil,
        cost_at_start: t.cost.total,
        tokens_at_start: t.cost.tokens
    }

  @request_errors [
    "Already processing a message",
    "Unknown or expired SDK tool call",
    "SDK tool call belongs to another owner or session",
    "SDK tool call was cancelled"
  ]
  @doc "An error frame that refuses one of our requests (a send or a tool_result), not the turn's own failure."
  def request_error?(%{"message" => m}) when is_binary(m), do: Enum.any?(@request_errors, &String.starts_with?(m, &1))
  def request_error?(_), do: false

  @generic ["", "error", "err", "failed", "turn failed", "unknown", "unknown error", "null", "nil"]

  @doc "True for a failure text that says nothing (\"error\", \"failed\", blank)."
  def generic?(nil), do: true
  def generic?(s), do: String.downcase(String.trim(to_string(s))) in @generic

  @doc """
  The real reason carried by a jcode frame (`error` / `turn_failed`): its message, reason or error
  text plus its code (`"rate limited (code 429)"`), never a bare "error". `what` names the frame
  for the fallback when the frame carries nothing but a generic word.
  """
  def reason_text(ev, what \\ "frame") do
    msg = Enum.find([ev["message"], ev["reason"], ev["error"], ev["detail"]], &(is_binary(&1) and not generic?(&1)))

    msg =
      msg ||
        Enum.find_value([ev["error"], ev["reason"]], fn
          %{} = m -> m["message"] || m["reason"]
          _ -> nil
        end)

    code = ev["code"] && to_string(ev["code"])
    code = if code && not generic?(code), do: code

    cond do
      msg && code -> "#{msg} (code #{code})"
      msg -> to_string(msg)
      code -> "jcode #{what} #{code}"
      true -> "jcode #{what} without a message#{raw_hint(ev)}"
    end
  end

  defp raw_hint(ev) do
    r = Enum.find([ev["message"], ev["reason"], ev["error"]], &(&1 != nil))
    if r, do: " (#{inspect(r, limit: 5)})", else: ""
  end

  # a turn_failed frame: its own reason, else the error frame seen during the turn, else a fallback
  # that still says what happened
  defp failed_text(ev, seen) do
    own = reason_text(ev, "turn_failed")

    cond do
      not String.starts_with?(own, "jcode turn_failed without") -> own
      seen && not generic?(seen) -> seen
      true -> own
    end
  end

  @doc "`{summary, t}` for a turn end frame (`turn_done`, `turn_stopped`, `turn_failed`)."
  def finish(%__MODULE__{} = t, %{"ev" => kind} = ev, now \\ System.monotonic_time(:millisecond)) do
    error = if kind == "turn_failed", do: failed_text(ev, t.error), else: t.error

    outcome =
      case kind do
        "turn_stopped" -> "aborted"
        _ -> if error, do: "errored", else: "done"
      end

    s =
      %{
        "outcome" => outcome,
        "duration_s" => if(t.started_ms, do: Float.round((now - t.started_ms) / 1000, 1)),
        "tools_used" => t.tools |> MapSet.to_list() |> Enum.sort(),
        "cost_delta_usd" => Cost.r6(t.cost.total - t.cost_at_start),
        "tokens" => t.cost.tokens - t.tokens_at_start,
        "last_text" => t.last_text,
        "cost" => Cost.stats(t.cost),
        "model" => t.model
      }
      |> then(fn s ->
        case context(t) do
          nil -> s
          c -> Map.put(s, "context", c)
        end
      end)
      |> then(fn s -> if error, do: Map.put(s, "error", error), else: s end)

    {s, %{t | active: false, started_ms: nil, tools: MapSet.new(), error: nil, last_text: nil}}
  end
end
