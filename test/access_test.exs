defmodule Polianka.AccessTest do
  use ExUnit.Case, async: false
  alias Polianka.Access
  alias Polianka.Tools.Hub.Starts

  @moduletag :tmp_dir

  defp spec(o \\ %{}) do
    %{
      profile: "bwrap",
      ro_overlays: ["/r/.git/hooks"],
      masked: ["/home/u/.ssh"],
      landlock: false,
      argv_sha: "abc",
      session: "s1",
      inputs: %{
        access:
          Map.merge(%{"write" => ["src/**"], "data_write" => ["/data/x"], "network" => "hub-only", "commit" => true}, o)
      },
      effective: %{
        root: "/r",
        cwd: "/r",
        writes: [
          %{path: "/r/src", kind: :write, entry: "src/**"},
          %{path: "/r/.git", kind: :commit, entry: nil},
          %{path: "/data/x", kind: :data_write, entry: "/data/x"}
        ],
        always: [
          %{path: "/r/scratch", kind: :scratch},
          %{path: "/run/s1/tmp", kind: :tmp},
          %{path: "/run/s1", kind: :host}
        ],
        tmp: %{host: "/run/s1/tmp", inside: "/tmp"},
        network: "hub-only",
        jobs: false,
        commit: true
      }
    }
  end

  test "from_spec: rw, nodelete, tmp, host from the sandbox spec; JSON-safe record" do
    r = Access.from_spec(spec())
    assert Access.record?(r)
    assert r["rw"] == ["/r/src", "/r/.git", "/r/scratch"]
    assert r["nodelete"] == ["/data/x"]
    assert r["host"] == ["/run/s1"]
    assert r["tmp"] == %{"host" => "/run/s1/tmp", "inside" => "/tmp"}
    assert r["network"] == "hub-only" and r["commit"] and r["source"] == "sandbox" and r["session"] == "s1"
    assert r == r |> JSON.encode!() |> JSON.decode!()
    assert r["lines"]["writes"] == ["/r/src", "/r/.git", "/r/scratch", "/data/x (no delete)"]
  end

  test "covers?: write/delete/read, private /tmp, ro overlays, data no-delete" do
    r = Access.from_spec(spec())
    assert Access.covers?(r, "/r/src/a.ex", :write)
    assert Access.covers?(r, "/r/src/a.ex", :delete)
    refute Access.covers?(r, "/r/lib/a.ex", :write)
    refute Access.covers?(r, "/r/src/../lib/a.ex", :write)
    assert Access.covers?(r, "/data/x/f", :write)
    refute Access.covers?(r, "/data/x/f", :delete)
    assert Access.covers?(r, "/tmp/foo", :delete)
    refute Access.covers?(r, "/r/.git/hooks/pre-commit", :write)
    refute Access.covers?(r, "/home/u/.ssh/id", :read)
    assert Access.covers?(r, "/etc/hosts", :read)
    refute Access.covers?(nil, "/r/src", :write)
    # a bound folder under the host's /tmp is its own path, not the private tmp
    b = %{r | "rw" => ["/tmp/proj"]}
    assert Access.covers?(b, "/tmp/proj/f", :delete)
    assert Access.covers?(b, "/tmp/other", :write) and Access.host_path(b, "/tmp/other") == "/run/s1/tmp/other"
    refute Access.covers?(Access.none(), "/r/src", :write)
  end

  test "from_declared / for_spawn: lexical resolution against the root" do
    r = Access.from_declared(%{"write" => ["src/**", "/abs/d", "x/*.txt"], "data_write" => ["/data/y"]}, "/r")
    assert r["rw"] == ["/r/src", "/abs/d", "/r/x"]
    assert r["nodelete"] == ["/data/y"] and r["source"] == "declared"
    assert Access.for_spawn(%{"write" => ["**"]}, "/r")["rw"] == ["/r"]
    assert Access.for_spawn(%{"write" => []}, "/r")["source"] == "spawn_plan"
  end

  test "within?/widening: child against parent record" do
    parent = Access.from_spec(spec())
    assert Access.within?(Access.for_spawn(%{"write" => ["src/a/**"], "network" => "off"}, "/r"), parent)
    w = Access.widening(Access.for_spawn(%{"write" => ["lib/**"], "jobs" => true, "network" => "on"}, "/r"), parent)
    assert "writes: /r/lib" in w and "jobs: on" in w and "network: on" in w

    refute Access.within?(
             Access.for_spawn(%{"data_write" => ["/data/x/sub"], "write" => [], "network" => "off"}, "/r")
             |> Map.put("rw", ["/data/x/sub"]),
             parent
           )
  end

  test "read/of: sandbox.json record, legacy file, registry fallback, unknown", ctx do
    run = Path.join(ctx.tmp_dir, "run")
    File.mkdir_p!(run)
    rec = Access.from_spec(spec())
    File.write!(Path.join(run, "sandbox.json"), JSON.encode!(%{"rw" => [], "access" => rec}))

    info = fn
      "s1" -> %{run: run, home: "/h"}
      _ -> exit(:noproc)
    end

    reg = fn
      "s2" -> %{"cwd" => "/w", "access" => %{"write" => ["a"]}}
      _ -> nil
    end

    assert Access.of("s1", info: info, registry: reg) == rec
    assert Access.of("s2", info: info, registry: reg)["rw"] == ["/w/a"]
    assert Access.of("s3", info: info, registry: reg)["source"] == "none"

    File.write!(
      Path.join(run, "sandbox.json"),
      JSON.encode!(%{"rw" => [run, "/a", "/h"], "tmp" => %{"host" => "/t", "inside" => "/tmp"}})
    )

    l = Access.of("s1", info: info, registry: reg)
    assert l["rw"] == ["/a"] and Access.tmp_host(l) == "/t"
  end

  test "of_row: published record wins, else declared access of the row" do
    rec = Access.from_spec(spec())
    assert Access.of_row(%{"id" => "s1", "effective_access" => JSON.encode!(rec), "access" => %{}}) == rec
    d = Access.of_row(%{"id" => "s1", "cwd" => "/w", "access" => JSON.encode!(%{"write" => ["b"]})})
    assert d["rw"] == ["/w/b"] and d["source"] == "declared"
    assert Access.of_row(nil) == nil
  end

  test "announce: MFA from config, payload is sandbox.changed with effective_access" do
    Polianka.Config.put_test(:test_access_announce, {__MODULE__, :sink, [self()]})
    on_exit(fn -> Polianka.Config.delete_test(:test_access_announce) end)
    rec = Access.from_spec(spec())
    Access.announce("s1", rec)
    assert_receive {:ann, "sandbox.changed", "s1", %{"effective_access" => ^rec, "node" => "s1"}}
  end

  def sink(pid, type, sid, payload, _), do: send(pid, {:ann, type, sid, payload})

  test "Starts: parent record decides within_parent; old rows keep declared access" do
    parent = Access.from_spec(spec())

    assert {:ok, "within_parent"} =
             Starts.without_card(%{"write" => ["src/x/**"], "network" => "off"}, "research", nil, parent, %{root: "/r"})

    assert {:card, _} =
             Starts.without_card(%{"write" => ["/etc/**"], "network" => "off"}, "research", nil, parent, %{
               root: "/r",
               auto_approve: false
             })

    assert Starts.parent_access(%{"effective_access" => parent, "access" => %{}}) == parent
    assert Starts.parent_access(%{"access" => %{"write" => ["a"]}}) == %{"write" => ["a"]}
  end

  test "Root.Access and Actions.Access read the same template/default" do
    assert Polianka.Root.Access.template_for("build", nil) == Access.template("build", nil)
    assert PoliankaWeb.Actions.Access.default() == Access.blank()
    assert Polianka.Root.Access.effective_prompt_line(Access.from_spec(spec()), "fb") =~ "writes /r/src"
  end

  describe "host_roots/2 (edge host_scope's one source)" do
    test "record writables, cwd, own dirs, run dirs, private tmp; nil dropped, uniq" do
      rec = Access.from_spec(spec())
      r = Access.host_roots(rec, %{cwd: "/r", name: "w1", topic_root: "/t", run: "/run/s1", private_tmp: "/ptmp"})
      for w <- Access.writable(rec), do: assert(w in r)
      for p <- ["/r", "/r/dev/sessions/w1", "/t/dev/sessions/w1", "/run/s1", "/run/s1/tmp", "/ptmp"], do: assert(p in r)
      assert r == Enum.uniq(r)
    end

    test "without a record: the computed defaults; a bad name adds no own dirs" do
      assert Access.host_roots(nil, %{cwd: "/r", name: "../x", run: nil}) == ["/r"]
      assert Access.host_roots(nil, %{cwd: "/r", name: "w", topic_root: "/r"}) == ["/r", "/r/dev/sessions/w"]
    end

    test "own_dirs is pure and matches Sandbox.Session.own_dirs", %{tmp_dir: d} do
      dirs = Access.own_dirs("w", [d, nil, d])
      assert dirs == [Path.join([d, "dev", "sessions", "w"])]
      refute File.exists?(hd(dirs))
      assert Polianka.Sandbox.Session.own_dirs([name: "w", topic_root: d], d) == dirs
      assert File.dir?(hd(dirs))
    end
  end
end
