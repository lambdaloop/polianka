defmodule Polianka.Subcall.Jcode do
  @moduledoc """
  Sub-call transport through jcode's own login: one `jcode run --json --tool-profile none` per call,
  so the hub needs no API key. jcode reads the Claude OAuth login, refreshes it and sends the request
  the way its own sidecar does.

  The run uses a private jcode home (`<data_dir>/subcall/jcode-home`, `config :polianka, :subcall,
  jcode_home:`) whose `auth.json` links to the user's login (`~/.jcode/auth.json`), plus its own
  runtime dir and `JCODE_TEST_SESSION=1`. Sessions don't land in the user's history and no daemon is
  shared. Each call's session file is removed afterwards. No tools are exposed, so text in the input
  can't make the model act.
  """

  alias Polianka.Persist.Raw
  @doc "True when a jcode binary and a jcode Claude login are present."
  def available? do
    bin() != nil and login() != nil
  end

  def bin do
    b = Keyword.get(cfg(), :jcode_bin) || Polianka.Jcode.Daemon.configured_bin(Path.expand("~/.local/bin/jcode"))
    if is_binary(b) and File.exists?(b), do: b
  end

  @doc "The user's jcode login file (resolved), nil when there is no Claude account in it."
  def login do
    p = Keyword.get(cfg(), :jcode_auth) || Path.expand("~/.jcode/auth.json")

    with {:ok, real} <- realpath(p),
         {:ok, bin} <- File.read(real),
         {:ok, %{"anthropic_accounts" => [_ | _]}} <- JSON.decode(bin) do
      real
    else
      _ -> nil
    end
  end

  def home, do: Keyword.get(cfg(), :jcode_home) || Path.join([Polianka.Config.get(:data_dir), "subcall", "jcode-home"])

  defp cfg, do: Polianka.Config.get(:subcall)

  @doc "Transport: `call(model, context, opts)` with the `Polianka.Subcall.Http` result shape."
  def call(model, context, opts) do
    with b when is_binary(b) <- bin() || {:error, "no jcode binary"},
         auth when is_binary(auth) <- login() || {:error, "no jcode Claude login"},
         prompt = prompt(context),
         :ok <- check_size(prompt),
         :ok <- prepare(home(), auth) do
      timeout_s = max(div((opts[:timeout_ms] || 20_000) + 999, 1000), 1)

      args = [
        "-s",
        "KILL",
        Integer.to_string(timeout_s),
        b,
        "--no-update",
        "run",
        "--json",
        "--tool-profile",
        "none",
        "-p",
        "claude",
        "-m",
        model.id,
        prompt
      ]

      case System.cmd("timeout", args, env: env(home(), model.id), stderr_to_stdout: false, cd: home()) do
        {out, 0} -> decode(out)
        {_, 137} -> {:error, "jcode run timed out after #{timeout_s} s"}
        {out, code} -> {:error, "jcode run exited #{code}: #{String.slice(out, -300, 300)}"}
      end
    end
  rescue
    e -> {:error, Exception.message(e)}
  end

  # the prompt is one argv string: Linux refuses a single argument over 128 KiB (E2BIG)
  @max_prompt_bytes 120_000

  @doc false
  def check_size(prompt) when byte_size(prompt) <= @max_prompt_bytes, do: :ok

  def check_size(prompt),
    do:
      {:error, "prompt of #{byte_size(prompt)} bytes is too large for the jcode transport (limit #{@max_prompt_bytes})"}

  @doc false
  def prompt(%{system: sys, messages: msgs}) do
    body = Enum.map_join(msgs, "\n\n", fn m -> to_string(m.content) end)
    "<instructions>\n#{sys}\n</instructions>\n\nAnswer only as the instructions say. The input follows.\n\n#{body}"
  end

  @doc false
  def decode(out) do
    json = out |> String.split("\n") |> Enum.drop_while(&(not String.starts_with?(&1, "{"))) |> Enum.join("\n")

    case JSON.decode(json) do
      {:ok, %{"text" => text} = r} ->
        forget(r["session_id"])
        u = r["usage"] || %{}

        usage = %{
          input: u["input_tokens"] || 0,
          output: u["output_tokens"] || 0,
          cache_read: u["cache_read_input_tokens"] || 0,
          cache_write: u["cache_creation_input_tokens"] || 0
        }

        usage = Map.put(usage, :total_tokens, usage.input + usage.output + usage.cache_read + usage.cache_write)
        {:ok, %{content: [%{type: "text", text: text || ""}], usage: usage, stop_reason: "stop"}}

      _ ->
        {:error, "unexpected jcode run output: #{String.slice(out, 0, 200)}"}
    end
  end

  # private home: auth.json links to the user's login (re-linked if jcode replaced the link with a copy)
  @doc false
  def prepare(home, auth) do
    File.mkdir_p!(Path.join(home, "run"))
    link = Path.join(home, "auth.json")

    case File.read_link(link) do
      {:ok, ^auth} ->
        :ok

      _ ->
        _ = File.rm(link)
        Raw.symlink(:env, auth, link)
    end
  end

  # every inherited JCODE_* var is unset, then the private ones are set. The private home has no config.toml, so the
  # run would start on jcode's own default effort (low on Opus 5.5): the effort is the model's planned level.
  @doc false
  def env(home, model_id) do
    own = [
      {"JCODE_HOME", home},
      {"JCODE_ANTHROPIC_REASONING_EFFORT", Polianka.Jcode.Effort.default(model_id)},
      {"JCODE_RUNTIME_DIR", Path.join(home, "run")},
      {"JCODE_TEST_SESSION", "1"},
      {"JCODE_NO_AUTO_UPDATE", "1"}
    ]

    keep = Enum.map(own, &elem(&1, 0))
    inherited = for {k, _} <- System.get_env(), String.starts_with?(k, "JCODE_"), k not in keep, do: {k, nil}
    inherited ++ own
  end

  defp forget(sid) when is_binary(sid) do
    if String.match?(sid, ~r/^[A-Za-z0-9_-]+$/) do
      dir = Path.join(home(), "sessions")

      for f <-
            (case File.ls(dir) do
               {:ok, l} -> l
               _ -> []
             end),
          String.starts_with?(f, sid),
          do: File.rm(Path.join(dir, f))
    end

    :ok
  end

  defp forget(_), do: :ok

  defp realpath(p) do
    case System.cmd("realpath", ["-e", p], stderr_to_stdout: true) do
      {out, 0} -> {:ok, String.trim(out)}
      _ -> :error
    end
  rescue
    _ -> :error
  end
end
