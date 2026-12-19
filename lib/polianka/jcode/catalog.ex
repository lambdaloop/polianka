defmodule Polianka.Jcode.Catalog do
  @moduledoc """
  jcode's live model catalog, login checks and thinking levels for the hub pickers
  (port of TS ext/host/jcode-map.ts jcodeCatalog, liveJcodeCatalog, jcodeUnavailable*,
  applyJcodeThinking).

  The IO functions take `req`, a `fn body -> {:ok, frame} | {:error, why} end` that sends one
  harness request for the session and waits for its reply (`Session.Server.call/3`).
  """

  @doc "The picker's provider key for a jcode provider name (Claude spellings are anthropic)."
  def provider_key(name) do
    case name |> to_string() |> String.trim() |> String.downcase() do
      "" -> "jcode"
      k when k in ["claude", "claude-oauth", "claude-api"] -> "anthropic"
      k -> k
    end
  end

  @doc "The provider of a bare model id when jcode's routes say nothing (`vendor/model` ids are OpenRouter's)."
  def provider_of_model("claude-" <> _), do: "anthropic"
  def provider_of_model("gpt-" <> _), do: "openai"

  def provider_of_model(id) when is_binary(id),
    do: if(String.contains?(id, "/"), do: "openrouter", else: "jcode")

  def provider_of_model(_), do: "jcode"

  # the provider prefixes jcode's model selection accepts (jcode selection.rs), plus the hub's own keys
  @prefixes ~w(anthropic claude claude-api claude-oauth anthropic-api openai openai-api openai-oauth copilot
               antigravity gemini google cursor bedrock openrouter jcode)

  @doc """
  `{provider, id}` of a stored or typed model: `provider/id` or `provider:id` with a provider jcode knows, else
  an OpenRouter `vendor/model` id (an old `auto/vendor/model` or `Fireworks/vendor/model` row keeps its id), else
  a bare id.
  """
  def split_model(m) when is_binary(m) and m != "" do
    case Regex.run(~r{^([^/:]+)[/:](.+)$}, m) do
      [_, p, id] ->
        cond do
          String.downcase(p) in @prefixes -> {provider_key(p), id}
          profile?(p) -> {p, id}
          String.contains?(id, "/") -> {"openrouter", id}
          true -> {"openrouter", m}
        end

      _ ->
        {provider_of_model(m), m}
    end
  end

  def split_model(_), do: {nil, nil}

  @doc """
  True when `name` is one of the user's own provider profiles (`[providers.<name>]` in `~/.jcode/config.toml`, or
  `opts[:home]`): `basalt-local/muse-glimmer` is that profile's model, not an OpenRouter id.
  """
  def profile?(name, opts \\ []) when is_binary(name), do: name in profiles(opts)

  @doc "The user's provider profile names from their jcode config.toml (read again when the file changes)."
  def profiles(opts \\ []) do
    path = Path.join(opts[:home] || user_home(), "config.toml")

    case File.stat(path, time: :posix) do
      {:ok, %{mtime: t, size: n}} ->
        key = {__MODULE__, :profiles, path}

        case :persistent_term.get(key, nil) do
          {{^t, ^n}, names} ->
            names

          _ ->
            names = read_profiles(path)
            :persistent_term.put(key, {{t, n}, names})
            names
        end

      _ ->
        []
    end
  end

  defp read_profiles(path) do
    case File.read(path) do
      {:ok, bin} ->
        ~r/^\s*\[\[?\s*providers\.("?)([^\]".\s]+)\1/m
        |> Regex.scan(bin)
        |> Enum.map(&List.last/1)
        |> Enum.uniq()

      _ ->
        []
    end
  end

  defp user_home,
    do: Polianka.Config.get(:user_jcode_home) || Path.join(System.user_home() || "/nonexistent", ".jcode")

  @doc "The picker key of a jcode route: OpenRouter routes are `openrouter` (their label is the upstream host)."
  def route_key(%{"api_method" => "openrouter"}), do: "openrouter"
  def route_key(r), do: provider_key(r["provider"])

  @doc "The model spec jcode's set_model takes: provider-qualified (`claude:<id>`), so jcode never guesses."
  def model_spec(provider, id) do
    p = provider_key(provider)
    known = if p == "jcode", do: provider_of_model(id), else: p

    cond do
      known == "jcode" -> id
      known == "anthropic" -> "claude:" <> id
      true -> known <> ":" <> id
    end
  end

  @doc "Picker rows `%{provider, id, name, reasoning}`: one per model and provider with a usable login."
  def catalog(models, routes) do
    routes = Enum.filter(routes || [], &(is_map(&1) and &1["model"] != nil))
    by = Enum.group_by(routes, &to_string(&1["model"]))

    ids =
      case models || [] do
        [] -> routes |> Enum.filter(& &1["available"]) |> Enum.map(&to_string(&1["model"])) |> Enum.uniq()
        ms -> ms
      end

    rows =
      for id <- ids, provider <- providers(by[id], id) do
        %{"provider" => provider, "id" => id, "name" => id, "reasoning" => true}
      end

    Enum.uniq_by(rows, &{&1["provider"], &1["id"]})
  end

  defp providers(rs, id) when rs in [nil, []], do: [provider_of_model(id)]

  defp providers(rs, _id),
    do: rs |> Enum.filter(& &1["available"]) |> Enum.map(&route_key/1) |> Enum.uniq()

  @doc "One line saying why jcode cannot run provider/id (missing login), or nil."
  def unavailable(routes, provider, id) do
    rs = Enum.filter(routes || [], &(is_map(&1) and &1["model"] == id and route_key(&1) == provider))

    if rs == [] or Enum.any?(rs, & &1["available"]) do
      nil
    else
      why = rs |> Enum.map(&String.trim(to_string(&1["detail"] || ""))) |> Enum.find(&(&1 != "")) || "no login"
      "#{id} is not available on #{provider}: #{why}. Log in with: jcode login --provider #{login_name(provider)}"
    end
  end

  defp login_name("anthropic"), do: "claude"
  defp login_name(p), do: p

  @doc "A jcode refusal as one line: first line, `invalid_request:` prefix and auth-retry tail dropped."
  def refusal(e) do
    if(is_binary(e), do: e, else: inspect(e))
    |> String.split("\n")
    |> hd()
    |> String.replace(~r/^invalid_request:\s*/, "")
    |> String.replace(~r/\s*\(retried after reloading auth from disk:.*$/, "")
    |> String.trim()
  end

  @doc "polianka thinking level -> jcode reasoning effort (`off` is `none`)."
  def effort("off"), do: "none"
  def effort(l), do: to_string(l)

  @doc "Routes from get_runtime_info (nil when unanswered)."
  def routes(req) do
    case req.(%{req: "get_runtime_info"}) do
      {:ok, %{"routes" => rs}} when is_list(rs) -> rs
      _ -> nil
    end
  end

  @doc """
  The rows jcode can switch to now; `refresh: true` re-discovers and waits up to `wait_ms` (4 s) for a changed list.
  `{:error, why}` when no model is usable (the list failed, is empty, or no listed model has a login), so an
  empty picker always has a reason.
  """
  def live(req, opts \\ []) do
    first = read(req)

    if opts[:refresh] do
      _ = req.(%{req: "runtime_command", command: "refresh_model_list", args: []})
      deadline = now() + Keyword.get(opts, :wait_ms, 4_000)
      poll(req, first, deadline, Keyword.get(opts, :poll_ms, 400))
    else
      first
    end
  end

  defp poll(req, first, deadline, step) do
    if now() >= deadline do
      first
    else
      Process.sleep(step)
      rows = read(req)
      if is_list(rows) and keys(rows) != keys(first), do: rows, else: poll(req, first, deadline, step)
    end
  end

  defp keys(rows) when is_list(rows), do: Enum.map(rows, &{&1["provider"], &1["id"]})
  defp keys(_), do: []

  defp read(req) do
    listed =
      case req.(%{req: "list_models"}) do
        {:ok, %{"models" => ms}} when is_list(ms) -> {:ok, ms}
        {:error, why} -> {:error, why}
        _ -> {:error, "jcode gave an unreadable model list"}
      end

    models =
      case listed do
        {:ok, ms} -> ms
        {:error, _} -> []
      end

    case catalog(models, routes(req)) do
      [] -> {:error, empty_why(listed, models)}
      rows -> rows
    end
  end

  defp empty_why({:error, why}, _models), do: why
  defp empty_why(_listed, []), do: "jcode listed no models"
  defp empty_why(_listed, _models), do: "jcode lists models but none has a usable login"

  @doc """
  The login check for a switch: nil when jcode can run provider/id. A missing login sends
  notify_auth_changed (a login made after the session started reloads) and re-checks for `wait_ms`.
  """
  def unavailable_after_auth_refresh(req, provider, id, opts \\ []) do
    case unavailable(routes(req), provider, id) do
      nil ->
        nil

      why ->
        _ = req.(%{req: "notify_auth_changed", provider: login_name(provider), session_id: nil})
        deadline = now() + Keyword.get(opts, :wait_ms, 2_000)
        recheck(req, provider, id, why, deadline, Keyword.get(opts, :poll_ms, 200))
    end
  end

  defp recheck(req, provider, id, why, deadline, step) do
    Process.sleep(step)

    cond do
      unavailable(routes(req), provider, id) == nil -> nil
      now() >= deadline -> why
      true -> recheck(req, provider, id, why, deadline, step)
    end
  end

  @doc """
  Set the reasoning effort for a polianka level. `{:ok, applied}`, `{:queued, level}` when jcode did
  not answer in time (it applies it before the turn's next request) or `{:error, refusal}`;
  `minimal`, which Anthropic lacks, falls back to `low`.
  """
  def apply_thinking(req, level) do
    tries = if level == "minimal", do: ["minimal", "low"], else: [level]

    Enum.reduce_while(tries, {:error, "no level"}, fn l, _ ->
      case req.(%{req: "set_reasoning_effort", effort: effort(l)}) do
        {:ok, _} -> {:halt, {:ok, l}}
        {:error, :timeout} -> {:halt, {:queued, l}}
        {:error, e} -> {:cont, {:error, refusal(e)}}
      end
    end)
  end

  defp now, do: System.monotonic_time(:millisecond)
end
