defmodule Polianka.Session.Server.ToolSetup do
  @moduledoc "The tool set, tool catalog and prompt additions a session registers with jcode."

  alias Polianka.Harness.H
  alias Polianka.Persist.Raw
  alias Polianka.Session.Server
  alias Polianka.Session.Server.{Connect, Gate}

  # jcode-map.ts:1052 JCODE_READ_ONLY ++ JCODE_DECIDED: gmail, calendar, computer use (anything unlisted) stay off
  @jcode_enabled ~w(read agentgrep todo bg compress decompress context_status memory conversation_search session_search initiative jcode_docs
                    write edit ipython apply_patch websearch webfetch mcp mcp_call mcp_search selfdev debug_socket swarm schedule schedule_ambient
                    scholar_search scholar_lookup scholar_citations scholar_references scholar_related scholar_fulltext
                    end_ambient_cycle request_permission send_message codemode batch integration_tools)
  @tool_budget_ms 9_000
  # The model as the picker and TS rows name it ("anthropic/claude-sonnet-5-5"): jcode's model_info
  # carries the provider's display name ("Claude"), so map it to the provider key.
  @provider_keys %{
    "claude" => "anthropic",
    "anthropic" => "anthropic",
    "claude-oauth" => "anthropic",
    "openai" => "openai",
    "chatgpt" => "openai",
    "deepseek" => "deepseek",
    "gemini" => "google",
    "google" => "google",
    "openrouter" => "openrouter"
  }

  def present?(nil), do: false
  def present?(""), do: false
  def present?(v) when v == %{}, do: false
  def present?(_), do: true

  # J45 (TS: "jcode build lacks session_tool_gate"): an unsandboxed session relies on the
  # per-call gate; a daemon without it would run tools unchecked. Opt-in: :require_tool_gate.
  def tool_gate_ok(sock, info, sandboxed) do
    if sandboxed or not Polianka.Config.get(:require_tool_gate) or "session_tool_gate" in (info.caps || []) do
      :ok
    else
      :gen_tcp.close(sock)
      {:error, :no_tool_gate}
    end
  end

  @doc false
  def tools(policy, role \\ nil, sandboxed \\ false) do
    # a sandboxed daemon is confined by the kernel (bwrap + Landlock): no per-call gate
    t = %{"gate" => not sandboxed, "system_prompt_append" => prompt_append(policy), "custom" => custom_specs(role)}
    Map.put(t, "enabled", policy[:enabled] || @jcode_enabled)
  end

  def prompt_append(policy) do
    case policy[:system_prompt_append] do
      p when is_binary(p) and p != "" ->
        String.slice(String.trim("You run under polianka-elixir.\n\n" <> String.replace(p, <<0>>, "")), 0, 60_000)

      _ ->
        "You run under polianka-elixir."
    end
  end

  def custom_specs(role) do
    Polianka.Tools.specs(role && to_string(role))
  rescue
    _ -> []
  end

  # jcode's model list, asked on this session's own link: its cached catalog answers during a turn
  @doc false
  def catalog_rows(id) do
    case H.live(fn body -> Server.call(id, body, 3_000) end) do
      [_ | _] = rows -> {:ok, rows}
      _ -> {:error, "jcode did not list its models"}
    end
  end

  # the session fields a tool context is built from, copied out so the context is built off the session process
  @ctx_keys [:id, :topic, :cwd, :role, :tool_ctx, :turn_actor, :last_human, :last_settled_at]

  @doc false
  def ctx_snapshot(d), do: Map.take(d, @ctx_keys)

  # a snapshot's tool context: its test override, else the default one
  @doc false
  def tool_ctx(snap), do: Map.get(snap, :tool_ctx) || default_ctx(snap)

  # the topic folder lookup walks the file system: run it in a task, never on the session process
  @doc false
  def topic_folder(cwd) do
    if ms = Polianka.Config.get(:test_topic_folder_delay_ms) do
      receive do
      after
        ms -> :ok
      end
    end

    Connect.topic_folder(cwd)
  end

  def default_ctx(d) do
    id = d.id

    Polianka.Tools.Ctx.build(id, d.topic, d.cwd, d.role,
      budget_ms: @tool_budget_ms,
      wt_root: topic_folder(d.cwd),
      emit: &Polianka.Edge.Runtime.HostDeps.emit/4,
      on_landed: &Polianka.Edge.Runtime.HostDeps.landed/1,
      actor: Map.get(d, :turn_actor),
      last_human: Map.get(d, :last_human),
      last_settled_at: Map.get(d, :last_settled_at),
      wake: fn handle, r -> Server.send_message(id, wake_text(handle, r)) end
    )
  end

  # what a finished async tool call tells the session: its output, or the real error (never an empty wake)
  @doc false
  def wake_text(handle, r) do
    case Gate.custom_output(r) do
      {_, err} when is_binary(err) and err != "" -> "[polianka] #{handle} failed: #{err}"
      {"", _} -> "[polianka] #{handle} finished: (no output)"
      {out, _} -> "[polianka] #{handle} finished: #{out}"
    end
  end

  # Idempotency key for a custom tool call. jcode's call ids ("sdk-N") restart with each daemon,
  # so the session's jcode id and the daemon identity are part of the key (a call re-sent to the
  # same daemon after a reattach keeps its key; a fresh daemon's "sdk-2" doesn't hit an old reply).
  @doc false
  def call_key(d, cid) do
    epoch = H.epoch(d) || Map.get(d, :daemon_epoch) || "nd"
    "#{Map.get(d, :jsid) || Map.get(d, :id)}/#{epoch}/#{cid}"
  end

  @doc false
  def model_spec(provider, m) when is_binary(provider) and provider != "" and is_binary(m) do
    cond do
      String.downcase(provider) == "openrouter" and not String.starts_with?(m, "openrouter/") ->
        "openrouter/" <> m

      String.contains?(m, "/") ->
        m

      true ->
        p = String.downcase(provider)
        "#{Map.get(@provider_keys, p, p)}/#{m}"
    end
  end

  def model_spec(_, m), do: m

  @doc false
  def tools_file(home, id), do: Path.join(home, "polianka-tools.#{id}.json")

  @doc "The tool config last accepted by the daemon (jcode rebinds a token owner only with identical config)."
  def read_tools(home, id) when is_binary(home) and is_binary(id) do
    with {:ok, b} <- File.read(tools_file(home, id)), {:ok, %{} = m} <- JSON.decode(b), do: m, else: (_ -> nil)
  end

  def read_tools(_, _), do: nil

  @doc false
  def write_tools(home, id, tools) when is_binary(home) and is_binary(id) and is_map(tools) do
    f = tools_file(home, id)
    tmp = f <> ".tmp"

    with :ok <- Raw.write(:secret, tmp, JSON.encode!(tools)),
         :ok <- File.chmod(tmp, 0o600),
         do: Raw.rename(:secret, tmp, f)
  rescue
    _ -> :error
  end

  def write_tools(_, _, _), do: :ok
end
