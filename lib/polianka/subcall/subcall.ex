defmodule Polianka.Subcall.Error do
  @moduledoc "A failed sub-call. `code`: :no_model | :timeout | :aborted | :provider_error | :empty."
  defexception [:code, :message, attempts: 0, usage: nil]
end

defmodule Polianka.Subcall do
  @moduledoc """
  Cheap-model sub-calls from the hub (port of ext/src/subcall/subcall.ts; core §1.1–1.2, 03 §7.2, 06 §3).

  One tool-less model call: no tools, no session, no transcript. The TS side used pi's in-process
  `modelRegistry.streamSimple` (pi's login); the hub has no pi, so it calls the provider's HTTP API
  directly through `Polianka.Subcall.Http` (Anthropic Messages, OpenAI-compatible chat completions)
  with API keys from the environment or config (see `Polianka.Subcall.Models`).

      Subcall.run(%{model: "anthropic/claude-haiku-5-5", system: s, messages: [user_text],
                    max_tokens: 800, purpose: "capture", timeout_ms: 20_000})
      #=> {:ok, %{text, usage, cost_usd, model, purpose, attempts, latency_ms, stop_reason}}
      #   | {:error, %Polianka.Subcall.Error{code: ...}}

  `run/2` blocks its caller for up to (retries + 1) × timeout: run it in a task
  (`Task.Supervisor.async_nolink(Polianka.Tasks, …)`), never in a GenServer loop.

  Deps (keyword, all optional, for tests): `:transport` (`fun(model, context, opts) ->
  {:ok, %{content | text, usage, stop_reason, error_message}} | {:error, reason}`, default
  `Polianka.Subcall.Http.call/3`), `:models` (the available model list, default
  `Polianka.Subcall.Models.available/0`), `:now` (ms), `:sleep`.
  """
  alias Polianka.Subcall.{Error, Models}

  @zero %{input: 0, output: 0, cache_read: 0, cache_write: 0, total_tokens: 0}
  def zero_usage, do: Map.put(@zero, :cost, %{total: 0})

  @doc "Resolve a model map or \"provider/id\" against the available models. `{:ok, m} | {:error, %Error{}}`."
  def resolve_model(_models, %{provider: _, id: _} = m), do: {:ok, m}

  def resolve_model(models, m) when is_binary(m) do
    case String.split(m, "/", parts: 2) do
      [p, id] when p != "" ->
        case Enum.find(models, &(&1.provider == p and &1.id == id)) do
          nil -> {:error, %Error{code: :no_model, message: "sub-call model #{m} is not available"}}
          found -> {:ok, found}
        end

      _ ->
        {:error, %Error{code: :no_model, message: "sub-call model #{m} is not available"}}
    end
  end

  def resolve_model(_, m),
    do: {:error, %Error{code: :no_model, message: "sub-call model #{inspect(m)} is not available"}}

  @doc "Cost in USD: the provider-reported total when present, else catalog price × tokens ($/Mtok)."
  def cost_of(model, u) do
    t = get_in(u, [:cost, :total])

    if is_number(t) and t > 0 do
      t
    else
      c = Map.get(model, :cost) || %{}

      ((c[:input] || 0) * u.input + (c[:output] || 0) * u.output + (c[:cache_read] || 0) * u.cache_read +
         (c[:cache_write] || 0) * u.cache_write) / 1.0e6
    end
  end

  defp add_usage(a, nil), do: a

  defp add_usage(a, b) do
    %{
      input: a.input + (b[:input] || 0),
      output: a.output + (b[:output] || 0),
      cache_read: a.cache_read + (b[:cache_read] || 0),
      cache_write: a.cache_write + (b[:cache_write] || 0),
      total_tokens: a.total_tokens + (b[:total_tokens] || 0),
      cost: %{total: (get_in(a, [:cost, :total]) || 0) + (get_in(b, [:cost, :total]) || 0)}
    }
  end

  @doc """
  One tool-less model call with a timeout per attempt (default 20 s, capped at 30 s) and retries on
  provider errors / timeouts (default 1 retry, 1 s backoff). Usage of failed attempts is included in
  the result (and in `Error.usage`) so cost accounting is complete.

  Request keys: `:model`, `:system`, `:messages` (strings are user turns, or `%{role, content}`),
  `:purpose`, `:max_tokens`, `:timeout_ms`, `:retries`, `:retry_delay_ms`, `:temperature`, `:reasoning`.
  """
  def run(req, deps \\ []) do
    now = Keyword.get(deps, :now, fn -> System.monotonic_time(:millisecond) end)
    sleep = Keyword.get(deps, :sleep, &Process.sleep/1)
    transport = Keyword.get(deps, :transport, &Polianka.Subcall.Http.call/3)
    models = Keyword.get_lazy(deps, :models, &Models.available/0)

    with {:ok, model} <- resolve_model(models, req[:model]) do
      t0 = now.()
      timeout = timeout_of(req)
      retries = req[:retries] || 1

      context = context_of(req)

      opts =
        %{timeout_ms: timeout}
        |> put_if(:max_tokens, req[:max_tokens])
        |> put_if(:reasoning, req[:reasoning])
        |> put_if(:temperature, req[:temperature])

      attempt(
        1,
        retries,
        %{
          model: model,
          context: context,
          opts: opts,
          transport: transport,
          timeout: timeout,
          req: req,
          now: now,
          sleep: sleep,
          t0: t0
        },
        zero_usage()
      )
    end
  end

  defp context_of(req) do
    %{
      system: req[:system] || "",
      messages:
        Enum.map(req[:messages] || [], fn
          m when is_binary(m) -> %{role: "user", content: m}
          %{role: r, content: c} -> %{role: to_string(r), content: c}
        end)
    }
  end

  defp timeout_of(req) do
    (req[:timeout_ms] || Polianka.Config.get(:subcall_default_ms)) |> min(Polianka.Config.get(:subcall_max_ms))
  end

  defp attempt(n, retries, c, usage) do
    case once(c) do
      {:ok, res} ->
        usage = add_usage(usage, res[:usage])
        stop = to_string(res[:stop_reason] || "stop")

        if stop in ["error", "aborted"] do
          code = if stop == "aborted", do: :aborted, else: :provider_error
          fail(n, retries, c, usage, %Error{code: code, message: res[:error_message] || "sub-call #{stop}"})
        else
          {:ok,
           %{
             text: text_of(res),
             usage: usage,
             cost_usd: cost_of(c.model, usage),
             model: label(c.model),
             purpose: c.req[:purpose],
             attempts: n,
             latency_ms: c.now.() - c.t0,
             stop_reason: stop
           }}
        end

      {:timeout} ->
        fail(n, retries, c, usage, %Error{code: :timeout, message: "sub-call timed out after #{c.timeout} ms"})

      {:error, reason, u} ->
        fail(n, retries, c, add_usage(usage, u), %Error{code: :provider_error, message: msg(reason)})
    end
  end

  defp fail(n, retries, c, usage, err) do
    err = %{err | attempts: n, usage: usage}

    cond do
      err.code == :aborted ->
        {:error, err}

      n <= retries ->
        c.sleep.(c.req[:retry_delay_ms] || 1000)
        attempt(n + 1, retries, c, usage)

      true ->
        {:error, err}
    end
  end

  # The transport runs in its own process so a hung HTTP client can be killed at the deadline.
  defp once(c) do
    task =
      Task.async(fn ->
        try do
          c.transport.(c.model, c.context, c.opts)
        rescue
          e -> {:error, Exception.message(e)}
        catch
          k, v -> {:error, "#{k}: #{inspect(v)}"}
        end
      end)

    case Task.yield(task, c.timeout) || Task.shutdown(task, :brutal_kill) do
      {:ok, {:ok, res}} when is_map(res) -> {:ok, res}
      {:ok, {:error, reason, usage}} -> {:error, reason, usage}
      {:ok, {:error, reason}} -> {:error, reason, nil}
      {:ok, other} -> {:error, "bad transport result: #{inspect(other) |> String.slice(0, 200)}", nil}
      {:exit, reason} -> {:error, inspect(reason), nil}
      nil -> {:timeout}
    end
  end

  defp text_of(%{content: content}) when is_list(content),
    do:
      content
      |> Enum.filter(&(to_string(&1[:type] || &1["type"]) == "text"))
      |> Enum.map_join("", &(&1[:text] || &1["text"] || ""))

  defp text_of(%{text: t}) when is_binary(t), do: t
  defp text_of(_), do: ""

  defp msg(r) when is_binary(r), do: r
  defp msg(r), do: inspect(r)

  def label(m), do: "#{m.provider}/#{m.id}"

  defp put_if(m, _k, nil), do: m
  defp put_if(m, k, v), do: Map.put(m, k, v)

  @doc """
  Triage model = explicit setting, else the cheapest available model of the root's provider that is
  not the root's own model (D35); nil if none. `root` nil: the cheapest available model of any provider.
  """
  def pick_triage_model(available, root, configured \\ nil)
  def pick_triage_model(_available, _root, configured) when is_binary(configured) and configured != "", do: configured

  def pick_triage_model(available, root, _) do
    price = fn m ->
      c = Map.get(m, :cost) || %{}
      if is_number(c[:input]) and is_number(c[:output]), do: c[:input] + c[:output], else: :infinity
    end

    available
    |> Enum.filter(&(root == nil or (&1.provider == root.provider and &1.id != root.id)))
    |> Enum.sort_by(&{price.(&1) == :infinity, if(price.(&1) == :infinity, do: 0, else: price.(&1)), &1.id})
    |> case do
      [m | _] -> label(m)
      [] -> nil
    end
  end

  @doc "Extract the first JSON object from a model answer (tolerates ```json fences and surrounding prose)."
  def extract_json(text) do
    t = String.trim(text || "")

    src =
      case Regex.run(~r/```(?:json)?\s*([\s\S]*?)```/i, t) do
        [_, inner] -> inner
        _ -> t
      end

    case :binary.match(src, "{") do
      :nomatch -> {:error, "no JSON object in the answer"}
      {start, _} -> scan(src, start, start, 0, false, false)
    end
  end

  defp scan(src, start, i, depth, in_str, esc) when i < byte_size(src) do
    c = :binary.at(src, i)

    cond do
      in_str and esc ->
        scan(src, start, i + 1, depth, true, false)

      in_str and c == ?\\ ->
        scan(src, start, i + 1, depth, true, true)

      in_str and c == ?" ->
        scan(src, start, i + 1, depth, false, false)

      in_str ->
        scan(src, start, i + 1, depth, true, false)

      c == ?" ->
        scan(src, start, i + 1, depth, true, false)

      c == ?{ ->
        scan(src, start, i + 1, depth + 1, false, false)

      c == ?} and depth == 1 ->
        case JSON.decode(binary_part(src, start, i + 1 - start)) do
          {:ok, v} -> {:ok, v}
          {:error, e} -> {:error, "bad JSON: #{inspect(e)}"}
        end

      c == ?} ->
        scan(src, start, i + 1, depth - 1, false, false)

      true ->
        scan(src, start, i + 1, depth, false, false)
    end
  end

  defp scan(_, _, _, _, _, _), do: {:error, "unterminated JSON object in the answer"}
end
