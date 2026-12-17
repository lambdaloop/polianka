defmodule Polianka.Scripts.PolianakPairTest do
  # bin/polianka-pair against a real hub router over HTTP: pairing start, approval, poll, node.env
  use ExUnit.Case, async: false
  alias Polianka.Migrate.NodeSetup
  alias PoliankaWeb.ExtHttp.HostStore
  alias PoliankaWeb.Fixtures

  @moduletag :tmp_dir
  @pair Path.expand("../../bin/polianka-pair", __DIR__)
  @node Path.expand("../../bin/polianka-node", __DIR__)

  defmodule Api do
    @moduledoc false
    @behaviour Plug
    def init(o), do: o

    def call(conn, _) do
      conn
      |> Plug.Parsers.call(Plug.Parsers.init(parsers: [:json], json_decoder: JSON))
      |> PoliankaWeb.Router.call(PoliankaWeb.Router.init([]))
    end
  end

  setup_all do
    Fixtures.start_core()
    :ok
  end

  setup %{tmp_dir: dir} do
    Application.put_env(:polianka, HostStore, path: Path.join(dir, "ext_hosts.db"))
    HostStore.reset_rate_limits()
    {:ok, web} = Bandit.start_link(plug: Api, port: 0, ip: :loopback, startup_log: false)
    {:ok, {_, port}} = ThousandIsland.listener_info(web)
    on_exit(fn -> Application.delete_env(:polianka, HostStore) end)
    %{port: port, topics: Path.join(dir, "topics"), home: Path.join(dir, "home")}
  end

  defp pair(ctx, args) do
    File.mkdir_p!(ctx.home)

    env = [
      {"POLIANKA_TOPICS_DIR", ctx.topics},
      {"HOME", ctx.home},
      {"POLIANKA_NODE_HOST", nil},
      {"POLIANKA_PAIR_TIMEOUT", "30"}
    ]

    System.cmd(System.find_executable("bash"), [@pair | args], env: env, stderr_to_stdout: true)
  end

  defp hub(ctx), do: "http://127.0.0.1:#{ctx.port}"

  # run the client in the background, decide its pending code once it shows up
  defp pair_and_decide(ctx, args, approve) do
    task = Task.async(fn -> pair(ctx, args) end)
    code = wait_code(50)
    HostStore.decide(code, approve, "test")
    Task.await(task, 40_000)
  end

  defp wait_code(0), do: flunk("no pending pairing appeared")

  defp wait_code(n) do
    case HostStore.pending() do
      [%{"code" => c} | _] ->
        c

      [] ->
        Process.sleep(100)
        wait_code(n - 1)
    end
  end

  defp env_file(ctx), do: Path.join(ctx.topics, "node.env")

  defp env_map(ctx) do
    for l <- String.split(File.read!(env_file(ctx)), "\n", trim: true), into: %{} do
      [k, v] = String.split(l, "=", parts: 2)
      {k, v}
    end
  end

  test "an approved pairing writes node.env 0600 with the hub url, the alias and a working token", ctx do
    File.mkdir_p!(ctx.topics)
    File.write!(env_file(ctx), "POLIANKA_WORKTREES=/w\nPOLIANKA_NODE_HOST=old\n")

    {out, 0} = pair_and_decide(ctx, ["--hub", hub(ctx), "--alias", "nodeb"], true)
    assert out =~ "Approve code"
    assert out =~ "paired as nodeb"

    assert File.stat!(env_file(ctx)).mode |> Bitwise.band(0o777) == 0o600
    m = env_map(ctx)
    assert m["POLIANKA_HUB_URL"] == "ws://127.0.0.1:#{ctx.port}/ws/topic"
    assert m["POLIANKA_NODE_HOST"] == "nodeb"
    assert m["POLIANKA_WORKTREES"] == "/w"
    refute Map.has_key?(m, "POLIANKA_HUB_TLS_VERIFY")
    assert HostStore.check(m["POLIANKA_HUB_TOKEN"], "nodeb") == {:ok, "nodeb"}
    assert NodeSetup.read(ctx.topics)["POLIANKA_HUB_TOKEN"] == m["POLIANKA_HUB_TOKEN"]
  end

  test "a denied pairing exits 3 and leaves node.env alone", ctx do
    {out, 3} = pair_and_decide(ctx, ["--hub", hub(ctx), "--alias", "nodeb"], false)
    assert out =~ "denied"
    refute File.exists?(env_file(ctx))
  end

  test "a second machine under a paired alias is refused, --replace pairs it again", ctx do
    {_, 0} = pair_and_decide(ctx, ["--hub", hub(ctx), "--alias", "nodeb"], true)
    first = env_map(ctx)["POLIANKA_HUB_TOKEN"]

    {out, 5} = pair(ctx, ["--hub", hub(ctx), "--alias", "nodeb"])
    assert out =~ "already paired"
    assert HostStore.pending() == []
    assert HostStore.check(first, "nodeb") == {:ok, "nodeb"}

    {_, 0} = pair_and_decide(ctx, ["--hub", hub(ctx), "--alias", "nodeb", "--replace", "--no-tls-verify"], true)
    m = env_map(ctx)
    assert m["POLIANKA_HUB_TLS_VERIFY"] == "0"
    assert HostStore.check(m["POLIANKA_HUB_TOKEN"], "nodeb") == {:ok, "nodeb"}
    assert HostStore.check(first, "nodeb") == :error
  end

  test "a plain http hub on another machine is refused before any request", ctx do
    {out, 2} = pair(ctx, ["--hub", "http://10.0.0.5:8452", "--alias", "nodeb"])
    assert out =~ "clear text"
    assert HostStore.pending() == []

    {out, 0} = pair(ctx, ["--hub", "http://10.0.0.5:8452", "--alias", "nodeb", "--insecure", "--dry-run"])
    assert out =~ "POLIANKA_HUB_URL=ws://10.0.0.5:8452/ws/topic"
  end

  test "an https hub maps to a wss topic link and bad aliases are refused", ctx do
    {out, 0} = pair(ctx, ["--hub", "https://hub.example.net/some/page", "--alias", "nodeb", "--dry-run"])
    assert out =~ "POLIANKA_HUB_URL=wss://hub.example.net/ws/topic"
    refute File.exists?(env_file(ctx))

    {_, 2} = pair(ctx, ["--hub", "https://hub.example.net", "--alias", "bad name"])
    {_, 2} = pair(ctx, ["--hub", "ftp://x", "--alias", "nodeb"])
  end

  test "polianka pair runs the pair client without a release or cookie", ctx do
    polianka = Path.expand("../../bin/polianka", __DIR__)
    env = [{"POLIANKA_TOPICS_DIR", ctx.topics}, {"POLIANKA_RELEASE", "/nonexistent"}, {"RELEASE_COOKIE", nil}]

    {out, 0} =
      System.cmd("bash", [polianka, "pair", "--hub", "https://h.example", "--alias", "nb", "--dry-run"],
        env: env,
        stderr_to_stdout: true
      )

    assert out =~ "would pair this machine as nb"
  end

  test "bin/polianka-node reads and keeps every node.env key" do
    text = File.read!(@node)
    [read_list] = Regex.run(~r/case "\$k" in\n\s+([^)]+)\)/, text, capture: :all_but_first)
    [keep_list] = Regex.run(~r/case "\$v" in ([^)]+)\)/, text, capture: :all_but_first)
    read = read_list |> String.split("|") |> Enum.map(&String.trim/1)
    keep = keep_list |> String.split("|") |> Enum.map(&String.trim/1)

    for k <- NodeSetup.keys() do
      assert k in read, "#{k} missing from load_node_env"
      assert k in keep or String.starts_with?(k, "POLIANKA_NODE_"), "#{k} dropped by the env scrub"
    end
  end

  test "the topic link honours POLIANKA_HUB_TLS_VERIFY", %{tmp_dir: dir} do
    opts = fn cfg ->
      Polianka.TopicNode.link_opts([id: "t1", topics_dir: dir] ++ cfg, nil, "wss://h/ws/topic")[:transport_opts]
    end

    assert opts.(hub_tls_verify: false)[:tls_verify] == false
    assert opts.(hub_tls_verify: true)[:tls_verify] == true
    assert opts.([])[:tls_verify] == true
  end
end
