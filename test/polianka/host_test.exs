defmodule Polianka.HostTest do
  # the host link is one named supervisor per node: not async
  use ExUnit.Case, async: false

  alias Polianka.FakeJcodeSupervisor, as: Fake
  alias Polianka.Host
  alias Polianka.Host.Listener
  alias Polianka.TestWait

  setup do
    dir = Path.join(System.tmp_dir!(), "phl-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(dir) end)
    path = Path.join(dir, "host.sock")
    start_supervised!({Host, path: path, create_dir: true})
    Polianka.Config.put_test(:host_link, true)
    %{dir: dir, path: path}
  end

  defp connect(path, token, opts \\ []) do
    fake = Fake.start(path, token, opts)
    assert_receive {:fake_hello, ^fake, reply}, 5_000
    {fake, reply}
  end

  test "listens on a 0700 directory with a 0600 socket", %{dir: dir, path: path} do
    assert Host.enabled?()
    assert Host.sock_path() == path
    assert Bitwise.band(File.stat!(dir).mode, 0o777) == 0o700
    assert Bitwise.band(File.stat!(path).mode, 0o777) == 0o600
  end

  test "a known token is accepted and the run gets the identity the hub issued", %{path: path} do
    {:ok, token} = Host.issue("/runs/a", "topic-1", "sess-1")
    assert {:ok, ^token} = Host.issue("/runs/a", "topic-1", "sess-1")

    {_fake, reply} = connect(path, token, sessions: ["j-sess"], os_pid: 777)
    assert reply.ok == true
    assert reply.body["role"] == "jcode"
    assert is_integer(reply.body["host_pid"])

    assert Host.connected?("/runs/a")
    e = Host.lookup("/runs/a")
    assert %{topic_id: "topic-1", session_id: "sess-1", state: "up", sessions: ["j-sess"]} = e
    assert e.hello["os_pid"] == 777
    refute Map.has_key?(e.hello, "token")
    assert [%{run: "/runs/a"}] = Host.list()
  end

  test "an unknown or missing token is refused and closed", %{path: path} do
    {:ok, _} = Host.issue("/runs/a", "topic-1", "sess-1")

    for token <- ["bogus", nil] do
      {fake, reply} = connect(path, token)
      assert reply.ok == false
      assert reply.error["code"] == "bad_request"
      assert_receive {:fake_closed, ^fake}, 5_000
    end

    refute Host.connected?("/runs/a")
  end

  test "a second connection with the same token is refused while the first lives", %{path: path} do
    {:ok, token} = Host.issue("/runs/a", "t", "s")
    {_f1, r1} = connect(path, token)
    assert r1.ok
    {f2, r2} = connect(path, token)
    refute r2.ok
    assert r2.error["code"] == "duplicate"
    assert_receive {:fake_closed, ^f2}, 5_000
    assert Host.connected?("/runs/a")
  end

  test "stop round trip: jcode.stop with the reason, :ok on the reply", %{path: path} do
    {:ok, token} = Host.issue("/runs/a", "t", "s")
    {fake, _} = connect(path, token)

    assert :ok = Host.stop("/runs/a", :topic_closed, 5_000)
    assert_receive {:fake, ^fake, %{kind: :req, type: "jcode.stop", body: %{"reason" => "topic_closed"}, id: "h-" <> _}}
    assert Host.stop("/runs/none", :user) == {:error, :not_connected}
  end

  test "stop: an error reply and a silent client", %{path: path} do
    {:ok, t1} = Host.issue("/runs/err", "t", "s")
    connect(path, t1, handler: fn _ -> {:error, "busy", "not now"} end)
    assert Host.stop("/runs/err") == {:error, {"busy", "not now"}}

    {:ok, t2} = Host.issue("/runs/mute", "t", "s")
    connect(path, t2, handler: fn _ -> :noreply end)
    assert Host.stop("/runs/mute", :user, 200) == {:error, :timeout}
  end

  test "stop_topic stops every connected run of the topic", %{path: path} do
    fakes =
      for run <- ["/runs/a", "/runs/b"] do
        {:ok, t} = Host.issue(run, "topic-x", "s-" <> Path.basename(run))
        {f, _} = connect(path, t)
        f
      end

    {:ok, t} = Host.issue("/runs/other", "topic-y", "s")
    {other, _} = connect(path, t)

    assert Enum.sort(Host.stop_topic("topic-x")) == [{"/runs/a", :ok}, {"/runs/b", :ok}]

    for f <- fakes,
        do: assert_receive({:fake, ^f, %{type: "jcode.stop", body: %{"reason" => "topic_closed"}}})

    refute_received {:fake, ^other, _}
  end

  test "work lists the supervisor's tasks", %{path: path} do
    task = %{"task_id" => "t1", "state" => "running", "os_pid" => 1234, "started_at" => "2026-01-01T00:00:00Z"}
    {:ok, token} = Host.issue("/runs/a", "t", "s")

    connect(path, token,
      handler: fn
        %{type: "work.list"} -> %{"tasks" => [task], "schedules" => []}
        _ -> %{}
      end
    )

    assert Host.work("/runs/a") == {:ok, [task]}
    assert Host.work("/runs/a", session_id: "s1") == {:ok, [task]}
    assert Host.work("/runs/none") == {:error, :not_connected}
  end

  test "a work.list reply that breaks the schema is an error", %{path: path} do
    {:ok, token} = Host.issue("/runs/a", "t", "s")
    connect(path, token, handler: fn _ -> %{"tasks" => "nope"} end)
    assert {:error, _} = Host.work("/runs/a")
  end

  test "state and session events are tracked", %{path: path} do
    {:ok, token} = Host.issue("/runs/a", "t", "s")
    {fake, _} = connect(path, token)

    Fake.event(fake, "jcode.state", %{"state" => "reloading", "generation" => 2})
    Fake.event(fake, "session.opened", %{"session_id" => "j1"})
    Fake.event(fake, "session.opened", %{"session_id" => "j2"})
    Fake.event(fake, "session.closed", %{"session_id" => "j1", "reason" => "ended"})
    Fake.event(fake, "something.new", %{"x" => 1})

    TestWait.until(fn -> match?(%{sessions: ["j2"]}, Host.lookup("/runs/a")) end)
    assert %{state: "reloading", generation: 2} = Host.lookup("/runs/a")
  end

  test "a disconnect marks the run down and fails its pending request", %{path: path} do
    {:ok, token} = Host.issue("/runs/a", "t", "s")
    me = self()

    {fake, _} =
      connect(path, token,
        handler: fn _ ->
          send(me, :asked)
          :noreply
        end
      )

    pending = Task.async(fn -> Host.stop("/runs/a", :user, 5_000) end)
    assert_receive :asked, 5_000
    Fake.close(fake)
    assert Task.await(pending) == {:error, :closed}

    TestWait.until(fn -> match?(%{conn: nil, state: "down"}, Host.lookup("/runs/a")) end)
    refute Host.connected?("/runs/a")
    assert Host.stop("/runs/a") == {:error, :not_connected}

    # the token stays valid: a restarted supervisor reconnects
    {_f, reply} = connect(path, token)
    assert reply.ok
    assert Host.connected?("/runs/a")
  end

  test "revoke forgets the run and its token", %{path: path} do
    {:ok, token} = Host.issue("/runs/a", "t", "s")
    :ok = Host.revoke("/runs/a")
    assert Host.lookup("/runs/a") == nil
    {_f, reply} = connect(path, token)
    refute reply.ok
  end

  test "a stale socket file is replaced, a live one is left alone", %{dir: dir, path: path} do
    stop_supervised!(Host)
    refute File.exists?(path)

    # a socket file nobody listens on (a crashed node)
    {:ok, ls} = :gen_tcp.listen(0, [:binary, ifaddr: {:local, path}, active: false])
    :gen_tcp.close(ls)
    assert File.exists?(path)
    start_supervised!({Host, path: path, create_dir: true})
    assert Host.enabled?()
    stop_supervised!(Host)

    # someone else listening: the host link stays off, the supervisor still starts
    {:ok, ls} = :gen_tcp.listen(0, [:binary, ifaddr: {:local, path}, active: false])
    on_exit(fn -> :gen_tcp.close(ls) end)
    start_supervised!({Host, path: path, create_dir: true})
    refute Host.enabled?()
    assert File.dir?(dir)
  end

  test "a group or world accessible socket directory is refused", %{dir: dir} do
    open = Path.join(dir, "open")
    File.mkdir_p!(open)
    File.chmod!(open, 0o755)
    assert {:error, {:dir_mode, ^open, "755"}} = Listener.ensure_dir(open, false)
    File.chmod!(open, 0o700)
    assert :ok = Listener.ensure_dir(open, false)
  end

  test "off: no host link env or binds", %{} do
    Polianka.Config.put_test(:host_link, false)
    Polianka.Config.put_test(:jcode_supervisor, "/opt/jcode-supervisor/bin/jcode-supervisor")
    refute Host.enabled?()
    assert Host.launch_link("/runs/a", "t", "s") == :off
    assert Host.link_binds() == nil
  end

  test "the edge supervisor's children are unchanged with the host link off" do
    ids = fn ->
      {:ok, {_flags, specs}} = Polianka.Edge.Supervisor.init(edge: true)
      Enum.map(specs, & &1.id)
    end

    Polianka.Config.put_test(:host_link, false)
    off = ids.()
    refute Host in off
    Polianka.Config.put_test(:host_link, true)
    on = ids.()
    assert List.delete(on, Host) == off
    assert Host in on
  end
end
