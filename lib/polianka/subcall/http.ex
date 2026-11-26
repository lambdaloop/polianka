defmodule Polianka.Subcall.Http do
  @moduledoc """
  Default sub-call transport: one non-streaming HTTP request with `:httpc` (no extra deps).
  Anthropic Messages API for provider "anthropic"; OpenAI chat completions for anything else
  (OpenAI or a compatible gateway via `base_urls`). The request timeout is the attempt's
  `timeout_ms` (the caller also kills the attempt at its deadline).
  """
  alias Polianka.Subcall.Models

  def call(%{via: :jcode} = model, context, opts), do: Polianka.Subcall.Jcode.call(model, context, opts)

  def call(model, context, opts) do
    with {:ok, _} <- Application.ensure_all_started(:inets),
         {:ok, _} <- Application.ensure_all_started(:ssl),
         key when is_binary(key) <- Models.api_key(model.provider) || {:error, "no API key for #{model.provider}"} do
      {url, headers, body} = request(model, context, opts, key)
      timeout = opts[:timeout_ms] || 20_000

      case :httpc.request(
             :post,
             {String.to_charlist(url), headers, ~c"application/json", JSON.encode!(body)},
             [timeout: timeout, connect_timeout: min(timeout, 10_000), ssl: ssl_opts()],
             body_format: :binary
           ) do
        {:ok, {{_, status, _}, _h, resp}} when status in 200..299 -> decode(model, resp)
        {:ok, {{_, status, _}, _h, resp}} -> {:error, "HTTP #{status}: #{String.slice(to_string(resp), 0, 300)}"}
        {:error, reason} -> {:error, inspect(reason)}
      end
    end
  end

  defp ssl_opts do
    [
      verify: :verify_peer,
      cacerts: :public_key.cacerts_get(),
      depth: 4,
      customize_hostname_check: [match_fun: :public_key.pkix_verify_hostname_match_fun(:https)]
    ]
  end

  def request(%{provider: "anthropic"} = m, ctx, opts, key) do
    body =
      %{
        "model" => m.id,
        "max_tokens" => opts[:max_tokens] || 1024,
        "system" => ctx.system,
        "messages" => Enum.map(ctx.messages, &%{"role" => &1.role, "content" => &1.content})
      }
      |> put_if("temperature", opts[:temperature])

    {Models.base_url("anthropic") <> "/v1/messages",
     [{~c"x-api-key", String.to_charlist(key)}, {~c"anthropic-version", ~c"2023-06-01"}], body}
  end

  def request(m, ctx, opts, key) do
    msgs = [
      %{"role" => "system", "content" => ctx.system}
      | Enum.map(ctx.messages, &%{"role" => &1.role, "content" => &1.content})
    ]

    body =
      %{"model" => m.id, "messages" => msgs}
      |> put_if("max_completion_tokens", opts[:max_tokens])
      |> put_if("temperature", opts[:temperature])
      |> put_if("reasoning_effort", opts[:reasoning] && to_string(opts[:reasoning]))

    {(Models.base_url(m.provider) || Models.base_url("openai")) <> "/v1/chat/completions",
     [{~c"authorization", String.to_charlist("Bearer " <> key)}], body}
  end

  @doc "Provider JSON → `{:ok, %{content, usage, stop_reason}}`."
  def decode(model, resp) do
    case JSON.decode(resp) do
      {:ok, %{"content" => content} = r} when is_list(content) ->
        anthropic_answer(content, r)

      {:ok, %{"choices" => [c | _]} = r} ->
        openai_answer(c, r)

      {:ok, other} ->
        {:error, "unexpected #{model.provider} answer: #{String.slice(inspect(other), 0, 200)}"}

      {:error, e} ->
        {:error, "bad JSON from #{model.provider}: #{inspect(e)}"}
    end
  end

  defp anthropic_answer(content, r) do
    u = r["usage"] || %{}

    usage = %{
      input: u["input_tokens"] || 0,
      output: u["output_tokens"] || 0,
      cache_read: u["cache_read_input_tokens"] || 0,
      cache_write: u["cache_creation_input_tokens"] || 0
    }

    {:ok,
     %{
       content: Enum.map(content, &%{type: &1["type"], text: &1["text"]}),
       usage: total(usage),
       stop_reason: stop(r["stop_reason"])
     }}
  end

  defp openai_answer(c, r) do
    u = r["usage"] || %{}
    cached = get_in(u, ["prompt_tokens_details", "cached_tokens"]) || 0

    usage = %{
      input: (u["prompt_tokens"] || 0) - cached,
      output: u["completion_tokens"] || 0,
      cache_read: cached,
      cache_write: 0
    }

    {:ok,
     %{
       content: [%{type: "text", text: get_in(c, ["message", "content"]) || ""}],
       usage: total(usage),
       stop_reason: stop(c["finish_reason"])
     }}
  end

  defp total(u), do: Map.put(u, :total_tokens, u.input + u.output + u.cache_read + u.cache_write)

  defp stop(r) when r in ["max_tokens", "length"], do: "length"
  defp stop(_), do: "stop"

  defp put_if(m, _k, nil), do: m
  defp put_if(m, k, v), do: Map.put(m, k, v)
end
