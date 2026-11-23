defmodule Polianka.CLI.OpenTest do
  use ExUnit.Case, async: false
  alias Polianka.CLI
  alias Polianka.CLI.Open

  defmodule Api do
    def put(k, v), do: :persistent_term.put({__MODULE__, k}, v)
    def get(k, d \\ nil), do: :persistent_term.get({__MODULE__, k}, d)
    def sessions, do: get(:sessions, [])
    def handle(c), do: (put(:handled, [c | get(:handled, [])]); %{"accepted" => true})
    def info(sid), do: get({:info, sid})

    def create(name, kw) do
      put(:created, {name, kw})
      sid = "s_new"
      put(:sessions, [%{"id" => sid, "topic" => name <> "-abc123", "role" => "manager", "status" => "starting", "cwd" => kw[:cwd], "slug" => kw[:slug]}])
      put({:info, sid}, %{id: sid, home: "/edge/home", run: "/edge/run", jsid: "session_new"})
      {:ok, %{topic: name <> "-abc123", manager: sid}}
    end
  end

  setup do
    for k <- [:sessions, :handled, :created], do: :persistent_term.erase({Api, k})
    tmp = Path.join(System.tmp_dir!(), "open-test-#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp)
    on_exit(fn -> File.rm_rf!(tmp) end)
    %{tmp: tmp, opts: [api: Api, state_dir: Path.join(tmp, "state"), host: "edge1", wait_ms: 0]}
  end

  test "open an adopted topic: elixir-adopt.json → home/run/jsid, paused manager resumed", %{tmp: tmp, opts: opts} do
    folder = Path.join(tmp, "proj")
    home = Open.ts_home(folder, "proj", opts[:state_dir])
    File.mkdir_p!(home)
    rec = %{"phase" => "adopted", "topic" => "t_abc", "gen" => "elixir-adopt-x",
            "manager" => %{"id" => "s_mgr", "jsid" => "session_old", "home" => home, "run" => "/tmp/pe-run/abc"}}
    File.write!(Path.join(home, "elixir-adopt.json"), JSON.encode!(rec))
    Api.put(:sessions, [%{"id" => "s_mgr", "topic" => "t_abc", "role" => "manager", "status" => "paused", "home" => home, "run" => "/tmp/pe-run/abc", "cwd" => folder}])
    Api.put({:info, "s_mgr"}, %{id: "s_mgr", home: home, run: "/tmp/pe-run/abc", jsid: "session_live"})

    assert {:ok, r} = Open.resolve("proj", folder, opts)
    assert %{home: ^home, run: "/tmp/pe-run/abc", jsid: "session_live", manager: "s_mgr", created: false} = r
    assert [%{"op" => "resume", "session" => "s_mgr"}] = Api.get(:handled)

    assert {:exec, argv} = Open.run("proj", folder, %{}, opts)
    assert argv == ["env", "JCODE_HOME=" <> home, "POLIANKA_JCODE_MANAGER_TOPIC=proj", "JCODE_EXTERNAL_SERVER=1",
                    "jcode", "--no-update", "--socket", "/tmp/pe-run/abc/jcode.sock", "--resume", "session_live"]
  end

  test "adopt record alone (manager not in the registry, no info) still resolves", %{tmp: tmp, opts: opts} do
    folder = Path.join(tmp, "p2")
    home = Open.ts_home(folder, "p2", opts[:state_dir])
    File.mkdir_p!(home)
    File.write!(Path.join(home, "elixir-adopt.json"), JSON.encode!(%{"phase" => "adopted", "topic" => "t2", "manager" => %{"id" => "s2", "jsid" => "j2", "run" => "/r2"}}))
    assert {:ok, %{home: ^home, run: "/r2", jsid: "j2"}} = Open.resolve("p2", folder, opts)
  end

  test "a live manager found by folder without a slug, no resume", %{tmp: tmp, opts: opts} do
    Api.put(:sessions, [%{"id" => "s3", "topic" => "foo-a1b2c3", "role" => "manager", "status" => "idle", "cwd" => tmp, "slug" => "foo"}])
    Api.put({:info, "s3"}, %{home: "/h", run: "/r", jsid: "j3"})
    assert {:ok, %{slug: "foo", jsid: "j3"}} = Open.resolve(nil, tmp, opts)
    assert Api.get(:handled) == nil
  end

  test "a new topic is created natively with the folder and opened", %{tmp: tmp, opts: opts} do
    assert {:ok, r} = Open.resolve("fresh", tmp, opts)
    assert %{created: true, manager: "s_new", home: "/edge/home", run: "/edge/run", jsid: "session_new", slug: "fresh"} = r
    assert {"fresh", kw} = Api.get(:created)
    assert kw[:cwd] == tmp and kw[:slug] == "fresh" and kw[:host] == "edge1"
  end

  test "unknown folder without a slug is an error; bad slug rejected", %{tmp: tmp, opts: opts} do
    assert {:error, "no topic in " <> _} = Open.resolve(nil, tmp, opts)
    assert {:error, "polianka: no topic in " <> _} = Open.run(nil, tmp, %{}, opts)
    assert {:error, "bad topic slug" <> _} = Open.resolve("Bad Slug", tmp, opts)
    assert Api.get(:created) == nil
  end

  test "CLI routes `topic open` with --headless ignored", %{tmp: tmp, opts: opts} do
    Application.put_env(:polianka, :cli_open, opts)
    on_exit(fn -> Application.delete_env(:polianka, :cli_open) end)
    assert {:error, "polianka: no topic in " <> _} = CLI.run(["topic", "open", "--headless"], nil, tmp)
    assert {:exec, ["env" | _]} = CLI.run(["topic", "open", "fresh"], nil, tmp, %{})
  end

  test "channel bin maps a versioned jcode to builds/current" do
    assert Open.channel_bin("/h/.jcode/builds/versions/1.2/jcode", fn _ -> true end) == "/h/.jcode/builds/current/jcode"
    assert Open.channel_bin("/h/.jcode/builds/versions/1.2/jcode", fn _ -> false end) == "/h/.jcode/builds/versions/1.2/jcode"
    assert Open.channel_bin("jcode") == "jcode"
  end
end
