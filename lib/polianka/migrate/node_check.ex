defmodule Polianka.Migrate.NodeCheck do
  @moduledoc """
  The preflight checks for the topic nodes a window will start: the launcher and the tools it needs exist, the node
  environment file (`polianka-migrate node-setup` writes it) names the hub link, this machine's name and a usable
  jcode, and the hub's side of the link is up with a token that is valid for that name. All read only; items are
  `%{scope, check, ok?, kind, detail}` like the rest of `Preflight`.

  Options: `node_bin` (path of `bin/polianka-node`), `find_fun/1` (executable lookup), `hub_fun/0`
  (`%{enabled: bool, hub: bool}`), `token_ok_fun/2`, `host`.
  """
  alias Polianka.Migrate.{Flip, NodeSetup}
  alias PoliankaWeb.ExtHttp.HostStore

  @tools ~w(jq flock timeout setsid)

  @doc "All node checks."
  def items(opts, topics_dir) do
    env = NodeSetup.read(topics_dir)
    [launcher(opts), tools(opts), node_env(opts, env, topics_dir), hub_link(opts, env)]
  end

  defp item(check, ok?, detail), do: %{scope: "all", check: check, ok?: ok?, kind: :hard, detail: detail}

  defp launcher(opts) do
    bin = opts[:node_bin]
    ok = is_binary(bin) and File.regular?(bin) and File.stat!(bin).mode |> Bitwise.band(0o111) != 0
    item("node launcher", ok, "bin/polianka-node is not executable at #{inspect(bin)}: the migration script names it")
  end

  defp tools(opts) do
    find = opts[:find_fun] || (&System.find_executable/1)
    missing = Enum.reject(@tools, &find.(&1)) ++ if(find.("nc") || find.("socat"), do: [], else: ["nc or socat"])
    item("node tools", missing == [], "the launcher needs #{Enum.join(missing, ", ")} on the node's PATH")
  end

  defp node_env(opts, env, topics_dir) do
    host = opts[:host] || Flip.host()
    need = ~w(POLIANKA_HUB_URL POLIANKA_HUB_TOKEN POLIANKA_NODE_HOST POLIANKA_JCODE_HOME POLIANKA_JCODE_BIN)

    missing = for k <- need, env[k] in [nil, ""], do: "#{k} missing"
    home = env["POLIANKA_JCODE_HOME"]
    bin = env["POLIANKA_JCODE_BIN"]

    problems =
      missing ++
        if(env["POLIANKA_NODE_HOST"] in [nil, host],
          do: [],
          else: ["POLIANKA_NODE_HOST is #{env["POLIANKA_NODE_HOST"]}, the catalog will say #{host}"]
        ) ++
        if(home in [nil, ""] or File.dir?(home), do: [], else: ["jcode home does not exist"]) ++
        if(bin in [nil, ""] or File.regular?(bin), do: [], else: ["jcode binary does not exist"])

    item(
      "node environment",
      problems == [],
      "#{NodeSetup.path(topics_dir)}: #{Enum.join(problems, "; ")} (run polianka-migrate node-setup)"
    )
  end

  defp hub_link(opts, env) do
    host = opts[:host] || Flip.host()
    state = (opts[:hub_fun] || (&hub_state/0)).()
    token = env["POLIANKA_HUB_TOKEN"]

    token_ok =
      is_binary(token) and (opts[:token_ok_fun] || (&HostStore.check/2)).(token, host) != :error

    problems =
      if(state.enabled, do: [], else: ["topic_link_enabled is off"]) ++
        if(state.hub, do: [], else: ["the TopicLink.Hub is not running"]) ++
        if(token_ok, do: [], else: ["the host token is missing or not valid for #{host}"])

    item("hub link", problems == [], Enum.join(problems, "; ") <> " (run polianka-migrate node-setup)")
  end

  defp hub_state do
    %{
      enabled: Polianka.Config.get(:topic_link_enabled) == true,
      hub: is_pid(Process.whereis(Polianka.TopicLink.Hub))
    }
  end
end
