defmodule Polianka.CLI.OpenOwnerTest do
  use ExUnit.Case, async: false
  alias Polianka.CLI.Open

  defmodule Api do
    def put(k, v), do: :persistent_term.put({__MODULE__, k}, v)
    def get(k, d \\ nil), do: :persistent_term.get({__MODULE__, k}, d)
    def sessions, do: get(:sessions, [])
    def handle(c), do: put(:handled, [c | get(:handled, [])]) && %{"accepted" => true}
    def info(_), do: nil
    def topic_name(_), do: nil
    def create(name, kw), do: put(:created, {name, kw}) && {:ok, %{topic: "t", manager: "m"}}
  end

  setup do
    for k <- [:sessions, :created, :handled], do: :persistent_term.erase({Api, k})
    :ok
  end

  defp mgr(id, cwd, kv \\ []),
    do:
      Map.merge(
        %{"id" => id, "role" => "manager", "status" => "idle", "cwd" => cwd, "topic" => "t_" <> id},
        Map.new(kv)
      )

  defp owner(slug, cwd), do: Open.owner(slug, cwd, api: Api)

  test "live when a non-finished manager or root runs for the folder" do
    Api.put(:sessions, [mgr("a", "/w/proj", %{"slug" => "proj"})])
    assert owner(nil, "/w/proj") == {:print, "live"}
    assert owner("proj", "/w/proj") == {:print, "live"}
    Api.put(:sessions, [mgr("a", "/w/proj", %{"role" => "root", "status" => "paused"})])
    assert owner(nil, "/w/proj") == {:print, "live"}
  end

  test "none for another folder, a finished manager, a worker or another slug" do
    Api.put(:sessions, [
      mgr("a", "/w/other"),
      mgr("b", "/w/proj", %{"status" => "complete"}),
      mgr("c", "/w/proj", %{"role" => "worker"}),
      mgr("d", "/w/proj", %{"status" => "released"})
    ])

    assert owner(nil, "/w/proj") == {:print, "none"}
    Api.put(:sessions, [mgr("a", "/w/proj", %{"slug" => "proj"})])
    assert owner("else", "/w/proj") == {:print, "none"}
  end

  test "live for a manager its topic closed (paused, manager_close): the open resumes it here, never a new topic" do
    closed = %{"status" => "paused", "status_reason" => "manager_close"}
    Api.put(:sessions, [mgr("a", "/w/proj", closed)])
    assert owner(nil, "/w/proj") == {:print, "live"}
    Api.put(:sessions, [mgr("a", "/w/proj", Map.put(closed, "slug", "proj"))])
    assert owner("proj", "/w/proj") == {:print, "live"}
  end

  test "a closed manager does not hide a live one in the same folder" do
    closed = %{"status" => "paused", "status_reason" => "manager_close"}
    Api.put(:sessions, [mgr("a", "/w/proj", closed), mgr("b", "/w/proj")])
    assert owner(nil, "/w/proj") == {:print, "live"}
  end

  test "complete and released give none, an idle manager gives live, other pause reasons stay live" do
    Api.put(:sessions, [mgr("a", "/w/proj", %{"status" => "complete"})])
    assert owner(nil, "/w/proj") == {:print, "none"}
    Api.put(:sessions, [mgr("a", "/w/proj", %{"status" => "released"})])
    assert owner(nil, "/w/proj") == {:print, "none"}
    Api.put(:sessions, [mgr("a", "/w/proj", %{"status" => "idle"})])
    assert owner(nil, "/w/proj") == {:print, "live"}
    Api.put(:sessions, [mgr("a", "/w/proj", %{"status" => "paused", "status_reason" => "topic_not_running"})])
    assert owner(nil, "/w/proj") == {:print, "live"}
  end

  test "reopen still finds a manager its topic closed: attach and open resume it, never create" do
    closed = %{"status" => "paused", "status_reason" => "manager_close"}
    Api.put(:sessions, [mgr("a", "/w/proj", closed)])
    assert {:print, "attached topic " <> _} = Open.attach(nil, "/w/proj", nil, api: Api)
    assert Enum.any?(Api.get(:handled, []), &(&1["op"] == "topic_attach"))
    assert {:error, _} = Open.resolve(nil, "/w/proj", api: Api, wait_ms: 0)
    assert Enum.any?(Api.get(:handled, []), &(&1["op"] == "resume" and &1["session"] == "a"))
    assert Api.get(:created) == nil
  end

  test "several topics in the folder count as live" do
    Api.put(:sessions, [mgr("a", "/w/proj", %{"slug" => "one"}), mgr("b", "/w/proj", %{"slug" => "two"})])
    assert owner(nil, "/w/proj") == {:print, "live"}
  end

  test "never creates, resumes or handles anything" do
    Api.put(:sessions, [mgr("a", "/w/proj", %{"status" => "paused"})])
    owner(nil, "/w/proj")
    owner("fresh", "/w/empty")
    assert Api.get(:created) == nil and Api.get(:handled) == nil
  end

  test "bad input is an error, never a verdict" do
    assert {:error, _} = owner(nil, "")
    assert {:error, "polianka: bad topic slug" <> _} = owner("Bad Slug", "/w/proj")
  end

  test "the CLI verb routes to owner" do
    Polianka.Config.put_test(:cli_open, api: Api)
    Api.put(:sessions, [mgr("a", "/w/proj")])
    assert Polianka.CLI.run(["topic", "owner"], nil, "/w/proj", %{}) == {:print, "live"}
    assert Polianka.CLI.run(["topic", "owner", "x"], nil, "/w/none", %{}) == {:print, "none"}
  end

  # a link client answering one tool_req (Polianka.EdgeLink.Client.tool_req/3 is a GenServer call)
  defp fake_client(res) do
    test = self()

    spawn_link(fn ->
      receive do
        {:"$gen_call", from, {:tool_req, f, timeout}} ->
          send(test, {:tool_req, f, timeout})
          GenServer.reply(from, res.(f))
      end
    end)
  end

  test "create on an edge-only node asks core over the link" do
    Polianka.Config.put_test(:roles, ["edge"])

    c =
      fake_client(fn f ->
        {:ok,
         %{
           "t" => "tool_res",
           "req_id" => f["req_id"],
           "ok" => true,
           "details" => %{"topic" => "t_1", "manager" => "s_1"}
         }}
      end)

    assert {:ok, %{topic: "t_1", manager: "s_1"}} =
             Open.create("proj", host: "ignored", cwd: "/w/proj", slug: "proj", explicit: true, client: c)

    assert_received {:tool_req, f, 30_000}
    assert %{"t" => "tool_req", "tool" => "_topic_create", "req_id" => "create-" <> _} = f
    assert f["args"] == %{"name" => "proj", "cwd" => "/w/proj", "slug" => "proj"}
  end

  test "a refused or unreachable create is an error" do
    Polianka.Config.put_test(:roles, ["edge"])
    c = fake_client(fn f -> {:ok, %{"req_id" => f["req_id"], "ok" => false, "is_error" => true, "text" => "nope"}} end)
    assert {:error, "core: nope"} = Open.create("p", cwd: "/w", slug: "p", client: c)
    c = fake_client(fn _ -> {:error, :offline} end)
    assert {:error, "core unreachable" <> _} = Open.create("p", cwd: "/w", slug: "p", client: c)
  end
end
