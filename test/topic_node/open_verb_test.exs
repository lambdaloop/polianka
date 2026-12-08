defmodule Polianka.TopicNode.OpenVerbTest do
  # the cli.sock `open` verb answers the manager's TUI argv (creation is covered by open_create_test.exs)
  use ExUnit.Case, async: false
  alias Polianka.TopicNode.{Boot, CliSocket, OpenApi}

  defmodule Api do
    def sessions,
      do: [
        %{
          "id" => "s_mgr",
          "topic" => "t1",
          "slug" => "proj",
          "role" => "manager",
          "status" => "idle",
          "home" => "/h",
          "run" => "/r",
          "cwd" => "/work"
        }
      ]

    def handle(_), do: %{"accepted" => true}
    def info(_), do: %{home: "/h", run: "/r", jsid: "session_1"}
    def create(_, _), do: {:error, "no create"}
    def moved(_, _), do: :none
  end

  setup do
    base = Path.join(System.tmp_dir!(), "pe-open-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(base, "t1"))
    File.chmod!(Path.join(base, "t1"), 0o700)
    on_exit(fn -> File.rm_rf(base) end)
    unless Process.whereis(Polianka.Tasks), do: start_supervised!({Task.Supervisor, name: Polianka.Tasks})
    cfg = Boot.config(id: "t1", topics_dir: base, halt: false, open_api: Api, stop_fun: fn _ -> :ok end)
    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    name = :"open_sock_#{System.unique_integer([:positive])}"
    start_supervised!({CliSocket, [name: name, cfg: cfg]}, id: name)
    {:ok, srv: name}
  end

  test "open answers the TUI argv of the topic's manager", %{srv: srv} do
    assert %{"ok" => true, "exec" => argv} =
             CliSocket.dispatch(srv, %{
               "verb" => "open",
               "slug" => "proj",
               "cwd" => "/work",
               "env" => %{"JCODE_BIN" => "/bin/jcode"}
             })

    assert ["env", "JCODE_HOME=/h", "POLIANKA_JCODE_MANAGER_TOPIC=proj" | _] = argv
    assert "/r/jcode.sock" in argv and "session_1" in argv
  end

  test "open of a name the node does not hold is an error, never a new topic", %{srv: srv} do
    assert %{"ok" => false, "error" => e} =
             CliSocket.dispatch(srv, %{"verb" => "open", "slug" => "other", "cwd" => "/work"})

    assert e =~ "no create"
  end

  # topic_open.qnt CLOSING_RETRY: a node closing its topic takes no new holder or open, it answers retry
  test "open and attach on a closing node answer retry and add no holder", %{srv: srv} do
    :sys.replace_state(srv, &%{&1 | closing: true})

    for verb <- ~w(open attach) do
      assert %{"ok" => false, "retry" => true, "closing" => true} =
               CliSocket.dispatch(srv, %{"verb" => verb, "slug" => "proj", "cwd" => "/work", "pid" => 77})
    end

    assert :sys.get_state(srv).holders == %{}
  end

  test "the node's own backend creates nothing without a topic id and never asks the hub" do
    assert {:error, text} = OpenApi.create("x", sessions_fun: fn -> [] end)
    assert text =~ "no topic id"
    assert OpenApi.moved("x", "/y") == :none
  end
end
