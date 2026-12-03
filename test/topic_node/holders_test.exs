defmodule Polianka.TopicNode.HoldersTest do
  use ExUnit.Case, async: true

  alias Polianka.TopicNode.Holders

  defmodule FakeCli do
    @moduledoc false
    use GenServer

    def start_link(opts), do: GenServer.start_link(__MODULE__, opts)
    def calls(pid), do: GenServer.call(pid, :calls)
    def put(pid, holders), do: GenServer.call(pid, {:put, holders})

    @impl true
    def init(opts), do: {:ok, %{holders: Keyword.get(opts, :holders, %{}), calls: [], test: opts[:test]}}

    @impl true
    def handle_call(:calls, _from, st), do: {:reply, Enum.reverse(st.calls), st}
    def handle_call({:put, h}, _from, st), do: {:reply, :ok, %{st | holders: h}}
    def handle_call(:holders, _from, st), do: {:reply, st.holders, %{st | calls: [:holders | st.calls]}}

    def handle_call({:holder, :del, pid}, _from, st) do
      {:reply, %{}, %{st | holders: Map.delete(st.holders, pid), calls: [{:del, pid} | st.calls]}}
    end

    def handle_call({:finish, :close}, _from, st) do
      send(st.test, :closed)
      {:reply, :ok, %{st | calls: [:close | st.calls]}}
    end
  end

  defp iso(ms_ago), do: DateTime.utc_now() |> DateTime.add(-ms_ago, :millisecond) |> DateTime.to_iso8601()

  defp start_holders(cli, extra \\ []) do
    base = [cfg: [id: "h1"], cli: cli, holders_ms: 20, presence_dir: nil, presence_ttl_ms: 1_000]
    opts = Keyword.merge(base, extra)
    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    name = :"holders_#{System.unique_integer([:positive])}"
    start_supervised!({Holders, [name: name] ++ opts})
  end

  describe "live/3" do
    @alive MapSet.new(["10", "11", "12"])
    defp opts(fresh), do: [alive_fun: &(&1 in @alive), fresh_fun: &(&1 in fresh), grace_ms: 1_000]

    test "a dead pid is not a holder" do
      holders = %{
        "10" => %{"kind" => "headless", "since" => iso(60_000)},
        "99" => %{"kind" => "headless", "since" => iso(0)}
      }

      assert Holders.live(holders, System.system_time(:millisecond), opts([])) == ["10"]
    end

    test "a tui needs a fresh presence file once past the grace period" do
      now = System.system_time(:millisecond)
      old = %{"kind" => "tui", "since" => iso(60_000)}
      assert Holders.live(%{"11" => old}, now, opts([])) == []
      assert Holders.live(%{"11" => old}, now, opts(["11"])) == ["11"]
      assert Holders.live(%{"11" => %{"kind" => "tui", "since" => iso(10)}}, now, opts([])) == ["11"]
    end

    test "a headless holder needs no presence file" do
      assert Holders.live(
               %{"12" => %{"kind" => "headless", "since" => iso(60_000)}},
               System.system_time(:millisecond),
               opts([])
             ) == ["12"]
    end
  end

  describe "presence_fresh?/4" do
    @describetag :tmp_dir

    test "reads host.pid files and honours the ttl", %{tmp_dir: dir} do
      d = Path.join(dir, "key1")
      File.mkdir_p!(d)
      file = Path.join(d, "box.4242")
      File.write!(file, "")
      now = System.system_time(:millisecond)
      assert Holders.presence_fresh?(dir, "4242", 20_000, now)
      refute Holders.presence_fresh?(dir, "4243", 20_000, now)
      File.touch!(file, System.os_time(:second) - 100)
      refute Holders.presence_fresh?(dir, "4242", 20_000, now)
      refute Holders.presence_fresh?(nil, "4242", 20_000, now)
    end
  end

  test "alive?/1 reads /proc" do
    assert Holders.alive?(System.pid())
    refute Holders.alive?("999999999")
    refute Holders.alive?("../etc")
  end

  test "two empty checks in a row close the topic, and only close" do
    {:ok, cli} = FakeCli.start_link(test: self())
    start_holders(cli)
    assert_receive :closed, 5_000
    calls = FakeCli.calls(cli)
    assert :close in calls
    # it looked and it closed: it never asked for anything that could start a node or a session
    assert Enum.all?(calls, &(&1 in [:holders, :close]))
  end

  test "a live holder keeps the node up, a dead one is dropped and then the node closes" do
    live = %{System.pid() => %{"kind" => "headless", "since" => iso(0)}}
    {:ok, cli} = FakeCli.start_link(test: self(), holders: live)
    start_holders(cli)
    refute_receive :closed, 300
    FakeCli.put(cli, %{"999999999" => %{"kind" => "headless", "since" => iso(0)}})
    assert_receive :closed, 5_000
    assert {:del, "999999999"} in FakeCli.calls(cli)
  end

  test "one empty check is not enough" do
    {:ok, cli} = FakeCli.start_link(test: self(), holders: %{})
    start_holders(cli, holders_ms: 400, empty_checks: 2)
    refute_receive :closed, 600
    assert_receive :closed, 2_000
  end

  test "a cli.sock that does not answer is not a reason to act" do
    start_holders(:no_such_cli_process)
    refute_receive :closed, 200
  end
end
