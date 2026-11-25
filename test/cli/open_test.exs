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
    def topic_name(t), do: get({:tname, t})

    # stands in for Polianka.Adopt.to_elixir: writes the adopt record the TS root home gets
    def adopt(cwd, slug) do
      put(:adopted, {cwd, slug})
      case get(:adopt_result) do
        {:ok, home} ->
          File.write!(Path.join(home, "elixir-adopt.json"), JSON.encode!(%{"phase" => "adopted", "topic" => "t_ts",
            "manager" => %{"id" => "s_ts", "jsid" => "j_ts", "run" => "/r_ts", "home" => home}}))
          {:ok, [%{id: "s_ts"}]}
        other -> other
      end
    end

    def create(name, kw) do
      put(:created, {name, kw})
      sid = "s_new"
      put(:sessions, [%{"id" => sid, "topic" => name <> "-abc123", "role" => "manager", "status" => "starting", "cwd" => kw[:cwd], "slug" => kw[:slug]}])
      put({:info, sid}, %{id: sid, home: "/edge/home", run: "/edge/run", jsid: "session_new"})
      {:ok, %{topic: name <> "-abc123", manager: sid}}
    end
  end

  setup do
    for k <- [:sessions, :handled, :created, :adopted, :adopt_result], do: :persistent_term.erase({Api, k})
    tmp = Path.join(System.tmp_dir!(), "open-test-#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp)
    on_exit(fn -> File.rm_rf(tmp) end)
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
    assert argv == ["env", "JCODE_HOME=" <> home, "POLIANKA_JCODE_MANAGER_TOPIC=proj", "POLIANKA_TOPIC_NAME=proj", "JCODE_SESSION_LABEL=proj", "JCODE_EXTERNAL_SERVER=1",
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

  test "topic list: this folder's Elixir managers and TS topics not moved yet, newest first", %{tmp: tmp, opts: opts} do
    Api.put(:sessions, [
      %{"id" => "s1", "role" => "manager", "status" => "idle", "cwd" => tmp, "slug" => "alpha", "topic" => "t_a", "updated_at" => "2026-11-23T10:00"},
      %{"id" => "s2", "role" => "manager", "status" => "complete", "cwd" => tmp, "slug" => "done", "topic" => "t_d"},
      %{"id" => "s3", "role" => "manager", "status" => "idle", "cwd" => "/elsewhere", "slug" => "far", "topic" => "t_f"},
      %{"id" => "s4", "role" => "builder", "status" => "idle", "cwd" => tmp, "slug" => "kid", "topic" => "t_a"}])
    for {dir, topic, name, at} <- [{"alpha", "t_a", "alpha", "2026-11-23T11:00"}, {"beta", "t_b", "beta", "2026-11-22T09:00"}] do
      File.mkdir_p!(Path.join([tmp, "dev/topics", dir]))
      File.write!(Path.join([tmp, "dev/topics", dir, "sessions.json"]), JSON.encode!(%{"topic" => topic, "root_session" => "r",
        "updated_at" => at, "sessions" => [%{"id" => "r", "name" => name, "status" => "idle"}]}))
    end
    assert [%{slug: "alpha", host: "elixir"}, %{slug: "beta", host: "ts", topic: "t_b"}] = Open.list(tmp, opts)
    assert {:print, "alpha\telixir\tidle\t2026-11-23T10:00\nbeta\tts\tidle\t2026-11-22T09:00"} = Open.list_text(tmp, opts)
  end

  test "pjcode with no slug shows the picker (shell test)" do
    {out, code} = System.cmd("bash", ["test/cli/pjcode_picker_test.sh"], stderr_to_stdout: true, env: [{"TMPDIR", System.tmp_dir!()}])
    assert code == 0, out
    refute out =~ "FAIL"
  end

  test "a topic still on the TS host is moved to Elixir and opened, never created twice", %{tmp: tmp, opts: opts} do
    home = Open.ts_home(tmp, "rodent", opts[:state_dir])
    File.mkdir_p!(home)
    File.write!(Path.join(home, "topic.json"), JSON.encode!(%{"sid" => "s_ts"}))
    Api.put(:adopt_result, {:ok, home})
    assert {:ok, %{manager: "s_ts", jsid: "j_ts", run: "/r_ts", created: false}} = Open.resolve("rodent", tmp, opts)
    assert Api.get(:adopted) == {tmp, "rodent"}
    assert Api.get(:created) == nil

    for k <- [:adopted, :handled], do: :persistent_term.erase({Api, k})
    File.rm!(Path.join(home, "elixir-adopt.json"))
    Api.put(:adopt_result, {:error, {:busy, :x}})
    assert {:error, "topic rodent is still on the TS host and moving it failed: " <> _} = Open.resolve("rodent", tmp, opts)
    assert Api.get(:created) == nil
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

  test "an id-only topic (adopted, no slug) shows its human name, never the t_ id", %{tmp: tmp, opts: opts} do
    tid = "t_01M7XDFDD2KVA2AVE6Y65G7JGF"
    Api.put(:sessions, [%{"id" => "s9", "topic" => tid, "role" => "manager", "status" => "idle", "cwd" => tmp, "name" => "manager"}])
    Api.put({:info, "s9"}, %{id: "s9", home: "/h9", run: "/r9", jsid: "j9"})
    Api.put({:tname, tid}, "jcode")
    assert [%{slug: "jcode", topic: ^tid}] = Open.list(tmp, opts)
    assert {:exec, argv} = Open.run(nil, tmp, %{}, opts)
    assert "POLIANKA_JCODE_MANAGER_TOPIC=jcode" in argv
    assert "POLIANKA_TOPIC_NAME=jcode" in argv
    assert Open.name_env("s9", Api) == ["POLIANKA_TOPIC_NAME=jcode", "JCODE_SESSION_LABEL=jcode"]
    assert Open.name_env("nope", Api) == []
    assert {:exec, _} = Open.run("jcode", tmp, %{}, opts)
    Api.put({:tname, tid}, nil)
    refute Enum.any?(Open.list(tmp, opts), &String.starts_with?(&1.slug, "t_"))
  end
end
