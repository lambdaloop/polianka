defmodule Polianka.Migrate.NodeSetup do
  @moduledoc """
  `polianka-migrate node-setup`: the one-time preparation of this machine for topic nodes, run in the live node.
  It switches the hub's topic link on (`topic_link_enabled`, and starts the `TopicLink.Hub` child that a boot with
  the flag off does not have), mints the host token for this machine's name when the current one is missing or no
  longer valid, and writes `<topics dir>/node.env` (0600), the file `bin/polianka-node` reads for the settings a
  node needs: hub URL and token, the machine name the catalog will use, and the jcode home, binary and worktrees
  of the live edge runtime. It moves no topic and is safe to run again (a valid token is kept).

  `run/1` returns `{lines, exit code}`; with `dry_run: true` it only says what it would do. Options (all with live
  defaults, the tests replace them): `topics_dir`, `runtime` (the edge runtime config), `jcode_bin`, `url`, `host`,
  `token_ok_fun/2`, `mint_fun/2`, `enable_fun/0`.
  """
  alias Polianka.Migrate.Flip
  alias Polianka.Persist.Raw
  alias PoliankaWeb.ExtHttp.HostStore

  @keys ~w(POLIANKA_HUB_URL POLIANKA_HUB_TOKEN POLIANKA_NODE_HOST POLIANKA_JCODE_HOME POLIANKA_JCODE_BIN
           POLIANKA_WORKTREES POLIANKA_REPO POLIANKA_EDGE POLIANKA_HUB_DATA POLIANKA_USER_DISPLAY_NAME
           POLIANKA_PROMPTS_DIR POLIANKA_HUB_TLS_VERIFY)

  @doc "The keys a node.env may set (bin/polianka-node keeps the same list)."
  def keys, do: @keys

  @doc "The path of the node environment file."
  def path(topics_dir), do: Path.join(topics_dir, "node.env")

  @doc "The settings of the node environment file as a map (empty when absent)."
  def read(topics_dir) do
    case File.read(path(topics_dir)) do
      {:ok, text} ->
        for line <- String.split(text, "\n", trim: true),
            [k, v] <- [String.split(line, "=", parts: 2)],
            k in @keys,
            into: %{},
            do: {k, v}

      _ ->
        %{}
    end
  end

  @doc "Where the topic dirs go: `topics_dir`, else POLIANKA_TOPICS_DIR, else `<data dir>/topics`."
  def topics_dir(opts) do
    opts[:topics_dir] || System.get_env("POLIANKA_TOPICS_DIR") ||
      Path.join(opts[:data_dir] || Polianka.Config.get(:data_dir), "topics")
  end

  @doc "Do it (or, with `dry_run: true`, describe it)."
  @spec run(keyword) :: {[String.t()], non_neg_integer}
  def run(opts \\ []) do
    topics_dir = topics_dir(opts)
    host = opts[:host] || Flip.host()
    old = read(topics_dir)
    keep? = old["POLIANKA_NODE_HOST"] == host and token_ok?(opts, old["POLIANKA_HUB_TOKEN"], host)

    with {:ok, url} <- url(opts),
         {:ok, base} <- settings(opts, url, host) do
      steps = [
        "topic link on, hub child running",
        if(keep?, do: "keep the host token of #{host}", else: "mint a host token for #{host}"),
        "write #{path(topics_dir)}"
      ]

      if opts[:dry_run] do
        {["node-setup (dry run): would do, in order:" | Enum.map(steps, &("  " <> &1))] ++ describe(base), 0}
      else
        apply_setup(opts, topics_dir, base, host, if(keep?, do: old["POLIANKA_HUB_TOKEN"]))
      end
    else
      {:error, text} -> {["node-setup: " <> text], 1}
    end
  end

  defp apply_setup(opts, topics_dir, base, host, kept) do
    with :ok <- (opts[:enable_fun] || (&enable/0)).(),
         token when is_binary(token) <- kept || (opts[:mint_fun] || (&mint/2)).(host, host),
         :ok <- write(topics_dir, Map.put(base, "POLIANKA_HUB_TOKEN", token)) do
      {[
         "node-setup: topic link on, token #{if kept, do: "kept", else: "minted"} for #{host}, wrote #{path(topics_dir)}"
       ], 0}
    else
      {:error, reason} -> {["node-setup failed: #{inspect(reason)}"], 1}
      other -> {["node-setup failed: #{inspect(other)}"], 1}
    end
  end

  defp describe(base), do: for({k, v} <- Enum.sort(base), do: "  #{k}=#{v}")

  defp url(opts) do
    case opts[:url] do
      u when is_binary(u) ->
        {:ok, u}

      _ ->
        case Polianka.Config.module_opts(PoliankaWeb.Endpoint)[:http] do
          [_ | _] = http -> {:ok, "ws://127.0.0.1:#{http[:port]}/ws/topic"}
          _ -> {:error, "the hub has no plain http listener to link to (https only is not supported yet)"}
        end
    end
  end

  # the live edge runtime's own settings: a node must run sessions the way the live node did
  defp settings(opts, url, host) do
    rt = opts[:runtime] || Polianka.Config.get(:edge_runtime) || []
    bin = opts[:jcode_bin] || Polianka.Config.get(:jcode_bin)

    base =
      [
        {"POLIANKA_HUB_URL", url},
        {"POLIANKA_NODE_HOST", host},
        {"POLIANKA_EDGE", rt[:edge]},
        {"POLIANKA_JCODE_HOME", rt[:home]},
        {"POLIANKA_JCODE_BIN", bin},
        {"POLIANKA_WORKTREES", rt[:worktrees_dir]},
        {"POLIANKA_REPO", rt[:repo]},
        {"POLIANKA_HUB_DATA", opts[:hub_data] || Polianka.Config.get(:live_data_dir)},
        {"POLIANKA_USER_DISPLAY_NAME", Polianka.Human.name()}
      ]
      |> Enum.filter(fn {_, v} -> is_binary(v) and v != "" end)
      |> Map.new()

    missing = for k <- ~w(POLIANKA_JCODE_HOME POLIANKA_JCODE_BIN), not is_map_key(base, k), do: k

    cond do
      missing != [] -> {:error, "the live runtime does not name #{Enum.join(missing, ", ")}"}
      Enum.any?(base, fn {_, v} -> String.contains?(v, ["\n", "\r"]) end) -> {:error, "a setting contains a line break"}
      true -> {:ok, base}
    end
  end

  defp token_ok?(_opts, nil, _host), do: false

  defp token_ok?(opts, token, host),
    do: (opts[:token_ok_fun] || (&HostStore.check/2)).(token, host) != :error

  defp mint(host, name), do: HostStore.add_host(host, name)

  @doc false
  def enable do
    Polianka.Config.put_runtime(:topic_link_enabled, true)

    case Supervisor.start_child(Polianka.Core.Supervisor, Polianka.TopicLink.Hub) do
      {:ok, _} -> :ok
      {:ok, _, _} -> :ok
      {:error, {:already_started, _}} -> :ok
      {:error, :already_present} -> restart_hub()
      {:error, reason} -> {:error, {:hub_child, reason}}
    end
  end

  defp restart_hub do
    case Supervisor.restart_child(Polianka.Core.Supervisor, Polianka.TopicLink.Hub) do
      {:ok, _} -> :ok
      {:error, :running} -> :ok
      {:error, reason} -> {:error, {:hub_child, reason}}
    end
  end

  @doc """
  On the hub: name its data dir in an existing `node.env`, so topic nodes set up before the value existed protect it
  from their next boot on. `:ok` also when there is no `node.env` or it already names the dir.
  """
  def record_hub_data(topics_dir, hub_data), do: record_hub_env(topics_dir, %{"POLIANKA_HUB_DATA" => hub_data})

  @doc """
  On the hub: put the hub's own settings (`key => value`, a nil value drops the key) in an existing `node.env`, so
  topic nodes pick them up at their next boot. `:ok` also when there is no `node.env` or nothing changes.
  """
  def record_hub_env(topics_dir, settings) do
    env = read(topics_dir)

    new =
      Enum.reduce(settings, env, fn {k, v}, acc ->
        if v in [nil, ""], do: Map.delete(acc, k), else: Map.put(acc, k, v)
      end)

    cond do
      env == %{} or new == env -> :ok
      Enum.any?(Map.values(new), &String.contains?(&1, ["\n", "\r"])) -> {:error, :line_break}
      true -> write(topics_dir, new)
    end
  end

  defp write(topics_dir, map) do
    File.mkdir_p!(topics_dir)
    File.chmod(topics_dir, 0o700)
    file = path(topics_dir)
    text = for {k, v} <- Enum.sort(map), into: "", do: "#{k}=#{v}\n"

    with :ok <- Raw.write_atomic(:marker, file, text) do
      File.chmod(file, 0o600)
    end
  end
end
