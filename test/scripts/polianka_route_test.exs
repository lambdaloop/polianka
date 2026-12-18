defmodule Polianka.Scripts.PoliankaRouteTest do
  # architecture B5: bin/polianka sends `topic open|attach|close` to a topic node when this machine's registry names
  # the topic for this folder, and to the live node otherwise. The host-node route is gone.
  use ExUnit.Case, async: true

  @script Path.expand("bin/polianka")

  setup do
    base = Path.join(System.tmp_dir!(), "pe-route-#{System.unique_integer([:positive])}")
    topics = Path.join(base, "topics")
    work = Path.join(base, "work")
    File.mkdir_p!(Path.join(base, "bin"))
    File.mkdir_p!(topics)
    File.mkdir_p!(work)
    File.cp!(@script, Path.join(base, "bin/polianka"))
    File.chmod!(Path.join(base, "bin/polianka"), 0o755)
    File.cp!(Path.expand("bin/polianka-index"), Path.join(base, "bin/polianka-index"))
    File.cp!(Path.expand("bin/polianka-paths.sh"), Path.join(base, "bin/polianka-paths.sh"))
    log = Path.join(base, "calls.log")
    File.write!(log, "")

    exe = fn path, body ->
      File.write!(path, "#!/usr/bin/env bash\n" <> body)
      File.chmod!(path, 0o755)
    end

    exe.(
      Path.join(base, "bin/polianka-node"),
      ~s(echo "NODE $*" >>"$FAKE_LOG"\n[[ "$1" == open && "$3" == boom ]] && { echo "node says no" >&2; exit 3; }\nprintf 'print\\nfrom node\\n'\n)
    )

    exe.(Path.join(base, "bin/polianka-host"), ~s(echo "HOST $*" >>"$FAKE_LOG"\n))

    exe.(
      Path.join(base, "rel"),
      ~s(echo "LIVE $*" >>"$FAKE_LOG"\n[[ -n "${FAKE_RC:-}" ]] && exit "$FAKE_RC"\nprintf '%b' "${FAKE_REPLY:-print\\nfrom live\\n}"\n)
    )

    on_exit(fn -> File.rm_rf(base) end)

    env = [
      {"POLIANKA_RELEASE", Path.join(base, "rel")},
      {"RELEASE_COOKIE", "x"},
      {"POLIANKA_TOPICS_DIR", topics},
      {"FAKE_LOG", log},
      {"XDG_CONFIG_HOME", Path.join(base, "cfg")},
      {"XDG_STATE_HOME", Path.join(base, "state")},
      {"POLIANKA_PRESENCE_DIR", Path.join(base, "presence")}
    ]

    {:ok, base: base, topics: topics, work: work, log: log, env: env, bin: Path.join(base, "bin/polianka")}
  end

  defp run(c, args, extra \\ []),
    do: System.cmd(c.bin, args, env: extra ++ c.env, cd: c.work, stderr_to_stdout: true)

  defp calls(c), do: c.log |> File.read!() |> String.split("\n", trim: true)

  defp register(c, slug \\ "proj", cwd \\ nil) do
    File.write!(
      Path.join(c.topics, "index.json"),
      JSON.encode!(%{"t1" => %{"slug" => slug, "home" => "ws1", "cwd" => cwd || c.work}})
    )
  end

  test "a registered topic goes to its node and never touches the live node", c do
    register(c)
    assert {"from node\n", 0} = run(c, ["topic", "open", "proj"])
    assert [line] = calls(c)
    assert line =~ ~r/^NODE open t1 proj --pid \d+ --cwd /
    assert {"from node\n", 0} = run(c, ["topic", "attach", "proj", "4242"])
    assert {"from node\n", 0} = run(c, ["topic", "close", "proj"])
    assert Enum.drop(calls(c), 1) == ["NODE heartbeat t1 proj 4242", "NODE leave t1 proj"]
  end

  test "an empty registry ({}) is no registry: the live node answers", c do
    File.write!(Path.join(c.topics, "index.json"), "{}")
    assert {"from live\n", 0} = run(c, ["topic", "open", "proj"])
    assert [live] = calls(c)
    assert live =~ "LIVE rpc"
  end

  test "no registry file: the live node answers, nothing else runs", c do
    assert {"from live\n", 0} = run(c, ["topic", "open", "proj"])
    assert [live] = calls(c)
    assert live =~ "LIVE rpc"
  end

  test "a registry without this slug or this folder leaves the topic to the live node", c do
    register(c, "other")
    assert {"from live\n", 0} = run(c, ["topic", "open", "proj"])
    assert Enum.all?(calls(c), &String.starts_with?(&1, "LIVE"))
  end

  defp register_all(c, entries),
    do: File.write!(Path.join(c.topics, "index.json"), JSON.encode!(Map.new(entries)))

  test "a registered name opens from any folder, on its own folder (the picker lists only this folder's, others open by name)",
       c do
    register(c, "proj", "/elsewhere")
    assert {"from node\n", 0} = run(c, ["topic", "open", "proj"])
    assert [line] = calls(c)
    assert line =~ ~r{^NODE open t1 proj --pid \d+ --cwd /elsewhere$}
  end

  test "the deepest registered folder holding this one wins, a folder holding other topics only matches itself", c do
    sub = Path.join(c.work, "jcode")
    File.mkdir_p!(Path.join(sub, "src"))
    File.mkdir_p!(Path.join(c.work, "other"))

    register_all(c, [
      {"tp", %{"slug" => "pi", "home" => "ws1", "cwd" => c.work}},
      {"tj", %{"slug" => "polianka", "home" => "ws1", "cwd" => sub}}
    ])

    assert {"from node\n", 0} = System.cmd(c.bin, ["topic", "open"], env: c.env, cd: Path.join(sub, "src"))
    assert List.last(calls(c)) =~ ~r{^NODE open tj polianka --pid \d+ --cwd #{sub}$}
    assert {"from node\n", 0} = System.cmd(c.bin, ["topic", "open"], env: c.env, cd: c.work)
    assert List.last(calls(c)) =~ ~r{^NODE open tp pi }
    # a folder under the pi topic's folder with no topic of its own never opens the pi topic
    assert {"from live\n", 0} = System.cmd(c.bin, ["topic", "open"], env: c.env, cd: Path.join(c.work, "other"))
    assert List.last(calls(c)) =~ "LIVE rpc"
  end

  test "a slug two entries share opens by the picker's slug@id", c do
    register_all(c, [
      {"ta", %{"slug" => "x", "home" => "ws1", "cwd" => "/a"}},
      {"tb", %{"slug" => "x", "home" => "ws1", "cwd" => "/b"}}
    ])

    assert {"from node\n", 0} = run(c, ["topic", "open", "x@tb"])
    assert [line] = calls(c)
    assert line =~ ~r{^NODE open tb x --pid \d+ --cwd /b$}
    # the bare shared name is never guessed, nor sent on to be created again
    assert {out, 2} = run(c, ["topic", "open", "x"])
    assert out =~ "several topics are named x; run pjcode with no name and pick one"
    assert length(calls(c)) == 1
  end

  test "topics sharing one folder: the picker lists every one of them, also from a folder below it", c do
    sub = Path.join(c.work, "src")
    File.mkdir_p!(sub)

    register_all(c, [
      {"tc", %{"slug" => "tailcycle", "home" => "ws1", "cwd" => c.work}},
      {"tf", %{"slug" => "universal-fish", "home" => "ws1", "cwd" => c.work}},
      {"tr", %{"slug" => "universal-rodent", "home" => "ws1", "cwd" => c.work}},
      {"tz", %{"slug" => "elsewhere", "home" => "ws1", "cwd" => "/z"}}
    ])

    for dir <- [c.work, sub] do
      {out, 0} =
        System.cmd("python3", [Path.join(c.base, "bin/polianka-index"), "rows", Path.join(c.topics, "index.json"), dir],
          env: c.env
        )

      slugs = out |> String.split("\n", trim: true) |> Enum.map(&hd(String.split(&1, "\t")))
      assert Enum.sort(slugs) == ["tailcycle", "universal-fish", "universal-rodent"]
    end

    # no name in a shared folder opens nothing by guess (the live node answers, which asks for a name); each name opens
    assert {"from live\n", 0} = System.cmd(c.bin, ["topic", "open"], env: c.env, cd: sub)
    assert {"from node\n", 0} = System.cmd(c.bin, ["topic", "open", "universal-fish"], env: c.env, cd: sub)
    assert List.last(calls(c)) =~ ~r{^NODE open tf universal-fish --pid \d+ --cwd #{c.work}$}
    refute Enum.any?(calls(c), &(&1 =~ "create"))
  end

  test "a nested topic folder lists its own topics first, then the shared folder above is not guessed", c do
    nested = Path.join(c.work, "fish")
    File.mkdir_p!(Path.join(nested, "data"))

    register_all(c, [
      {"tc", %{"slug" => "tailcycle", "home" => "ws1", "cwd" => c.work}},
      {"tf", %{"slug" => "fish", "home" => "ws1", "cwd" => nested}},
      {"tg", %{"slug" => "fish-two", "home" => "ws1", "cwd" => nested}}
    ])

    {out, 0} =
      System.cmd(
        "python3",
        [
          Path.join(c.base, "bin/polianka-index"),
          "rows",
          Path.join(c.topics, "index.json"),
          Path.join(nested, "data")
        ],
        env: c.env
      )

    assert out |> String.split("\n", trim: true) |> Enum.map(&hd(String.split(&1, "\t"))) |> Enum.sort() ==
             ["fish", "fish-two"]

    assert {"from node\n", 0} = System.cmd(c.bin, ["topic", "open", "fish"], env: c.env, cd: Path.join(nested, "data"))
    assert List.last(calls(c)) =~ ~r{^NODE open tf fish --pid \d+ --cwd #{nested}$}
  end

  test "the picker rows list this folder's topics only, its own first, shared slugs as slug@id", c do
    register_all(c, [
      {"ta", %{"slug" => "x", "home" => "ws1", "cwd" => Path.join(c.work, "a")}},
      {"tb", %{"slug" => "x", "home" => "ws1", "cwd" => Path.join(c.work, "b")}},
      {"tz", %{"slug" => "elsewhere", "home" => "ws1", "cwd" => "/z"}},
      {"tc", %{"slug" => "here", "home" => "ws1", "cwd" => c.work}}
    ])

    {out, 0} =
      System.cmd("python3", [Path.join(c.base, "bin/polianka-index"), "rows", Path.join(c.topics, "index.json"), c.work])

    slugs = out |> String.split("\n", trim: true) |> Enum.map(&hd(String.split(&1, "\t")))
    assert hd(slugs) == "here"
    assert Enum.sort(slugs) == ["here", "x@ta", "x@tb"]
  end

  test "rename ops of a registered topic (by id or slug) run on its node, others on the live node", c do
    register(c, "jcode")
    assert {"from node\n", 0} = run(c, ["topic", "rename", "jcode", "polianka"])
    assert {"from node\n", 0} = run(c, ["topic", "preview", "rename-undo", "t1"])
    assert {"from node\n", 0} = run(c, ["topic", "undo", "rename", "jcode", "h1"])
    assert {"from live\n", 0} = run(c, ["topic", "rename", "t_other", "x"])

    assert calls(c) |> Enum.take(3) == [
             "NODE topic-op t1 rename t1 polianka",
             "NODE topic-op t1 preview rename-undo t1",
             "NODE topic-op t1 undo rename t1 h1"
           ]

    assert List.last(calls(c)) =~ "LIVE rpc"
  end

  test "a topic the registry knows by another slug goes to the node the live node names", c do
    # the picker lists a moved topic by its display name; only the live node maps that name to the topic id
    register(c, "jcode")
    reply = [{"FAKE_REPLY", "print\\ntopic_node\\tt1\\tws1\\n"}]
    assert {"from node\n", 0} = run(c, ["topic", "open", "polianka"], reply)
    assert [owner, node] = calls(c)
    assert owner =~ "LIVE rpc"
    assert node =~ ~r/^NODE open t1 polianka --pid \d+ --cwd /
    assert {"from node\n", 0} = run(c, ["topic", "attach", "polianka", "4242"], reply)
    assert List.last(calls(c)) == "NODE heartbeat t1 polianka 4242"
  end

  test "other topic verbs stay on the live node even for a registered topic", c do
    register(c)
    assert {"from live\n", 0} = run(c, ["topic", "list"])
    assert Enum.all?(calls(c), &String.starts_with?(&1, "LIVE"))
  end

  test "a node that refuses stops the open with its exit code and message", c do
    register(c, "boom")
    assert {out, 3} = run(c, ["topic", "open", "boom"])
    assert out =~ "node says no"
  end

  test "the host-node route is gone: a host-node.env changes nothing and the script never names the host node", c do
    File.mkdir_p!(Path.join(c.env |> Map.new() |> Map.fetch!("XDG_CONFIG_HOME"), "polianka"))
    File.write!(Path.join(c.env |> Map.new() |> Map.fetch!("XDG_CONFIG_HOME"), "polianka/host-node.env"), "x=1\n")
    assert {"from live\n", 0} = run(c, ["topic", "open", "proj"])
    refute Enum.any?(calls(c), &String.starts_with?(&1, "HOST"))

    src = File.read!(@script)
    refute src =~ "host-node"
    refute src =~ "host_route"
    refute src =~ "polianka-host"
  end

  describe "a new name" do
    test "that the live node does not hold either is created on a node", c do
      register(c, "other", "/elsewhere")
      assert {"from node\n", 0} = run(c, ["topic", "open", "fresh"], [{"FAKE_REPLY", "print\\nnone\\n"}])
      assert [owner, create] = calls(c)
      assert owner =~ "LIVE rpc"
      assert create =~ ~r/^NODE create fresh --pid \d+ --cwd /
    end

    test "that the live node holds is the live node's", c do
      register(c, "other", "/elsewhere")
      assert {"from live\n", 0} = run(c, ["topic", "open", "fresh"])
      refute Enum.any?(calls(c), &String.starts_with?(&1, "NODE"))
    end

    test "is never created on a node when the live node cannot answer (no fallback)", c do
      register(c, "other", "/elsewhere")
      assert {_, 1} = run(c, ["topic", "open", "fresh"], [{"FAKE_RC", "1"}])
      refute Enum.any?(calls(c), &String.starts_with?(&1, "NODE"))
    end

    test "is left to the live node when no topic lives on a node at all", c do
      assert {"none\n", 0} = run(c, ["topic", "open", "fresh"], [{"FAKE_REPLY", "print\\nnone\\n"}])
      assert [live] = calls(c)
      assert live =~ "LIVE rpc"
    end

    test "with a bad slug is not asked about", c do
      register(c, "other", "/elsewhere")
      assert {_, _} = run(c, ["topic", "open", "Bad_Slug"], [{"FAKE_REPLY", "print\\nnone\\n"}])
      refute Enum.any?(calls(c), &String.starts_with?(&1, "NODE"))
    end
  end

  defmodule OwnerHub do
    # a hub's GET /api/topic_owner, as a node-only machine sees it
    import Plug.Conn
    def init(o), do: o

    def call(conn, _) do
      conn = fetch_query_params(conn)
      send_resp(conn |> put_resp_content_type("application/json"), status(conn), JSON.encode!(body(conn)))
    end

    defp authed?(conn), do: get_req_header(conn, "authorization") == ["Bearer tok"]
    defp status(conn), do: if(authed?(conn), do: if(conn.query_params["slug"] == "two", do: 409, else: 200), else: 401)

    defp body(conn) do
      case {authed?(conn), conn.query_params["slug"]} do
        {false, _} -> %{"error" => "auth"}
        {_, "here"} -> %{"owner" => "topic_node", "topic" => "t9", "home" => "m1", "slug" => "here"}
        {_, "there"} -> %{"owner" => "topic_node", "topic" => "t8", "home" => "m2", "slug" => "there"}
        {_, "two"} -> %{"error" => "several", "topics" => ["t1", "t2"]}
        {_, _} -> %{"owner" => "none"}
      end
    end
  end

  describe "a node-only machine (no cookie, node.env names a hub)" do
    defp node_only(c, url, token \\ "tok") do
      File.write!(
        Path.join(c.topics, "node.env"),
        "POLIANKA_HUB_URL=#{url}/ws/topic\nPOLIANKA_HUB_TOKEN=#{token}\nPOLIANKA_NODE_HOST=m1\n"
      )

      env =
        Enum.reject(c.env, fn {k, _} -> k == "RELEASE_COOKIE" end) ++
          [{"RELEASE_COOKIE", nil}, {"POLIANKA_DATA", Path.join(c.base, "nodata")}, {"HOME", c.base}]

      %{c | env: env}
    end

    defp hub do
      {:ok, web} = Bandit.start_link(plug: OwnerHub, port: 0, ip: :loopback, startup_log: false)
      {:ok, {_, port}} = ThousandIsland.listener_info(web)
      "ws://127.0.0.1:#{port}"
    end

    test "a name no node holds is created here, and the live node is never asked", c do
      c = node_only(c, hub())
      assert {"from node\n", 0} = run(c, ["topic", "open", "proj"])
      assert [line] = calls(c)
      assert line =~ ~r/^NODE create proj --pid \d+ --cwd /
    end

    test "a topic this machine's node holds opens on it", c do
      c = node_only(c, hub())
      assert {"from node\n", 0} = run(c, ["topic", "open", "here"])
      assert [line] = calls(c)
      assert line =~ ~r/^NODE open t9 here --pid \d+ --cwd /
    end

    test "a topic another machine holds is refused with where it lives", c do
      c = node_only(c, hub())
      assert {out, 3} = run(c, ["topic", "open", "there"])
      assert out =~ "topic there lives on m2: ssh m2 and run pjcode there"
      assert calls(c) == []
    end

    test "a name several topics share, or a refused token, is not opened", c do
      c = node_only(c, hub())
      assert {out, 2} = run(c, ["topic", "open", "two"])
      assert out =~ "several topics are named two"
      c = node_only(c, hub(), "wrong")
      assert {out, 1} = run(c, ["topic", "open", "proj"])
      assert out =~ "no hub of its own" and out =~ "refused: auth"
      assert calls(c) == []
    end

    test "a hub that does not answer, or any other command, says there is no hub here", c do
      c = node_only(c, "ws://127.0.0.1:1")
      assert {out, 1} = run(c, ["topic", "open", "proj"])
      assert out =~ "no hub of its own" and out =~ "did not answer"
      assert {out, 1} = run(c, ["topics"])
      assert out =~ "no hub of its own" and out =~ "http://127.0.0.1:1"
      assert calls(c) == []
    end

    test "without node.env a machine with no cookie still says the unit is not set up", c do
      env = Enum.reject(c.env, fn {k, _} -> k == "RELEASE_COOKIE" end)
      c = %{c | env: env ++ [{"RELEASE_COOKIE", nil}, {"POLIANKA_DATA", Path.join(c.base, "nodata")}, {"HOME", c.base}]}
      assert {out, 1} = run(c, ["topic", "open", "proj"])
      assert out =~ "no node cookie in"
      assert calls(c) == []
    end
  end
end
