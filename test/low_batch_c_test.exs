defmodule Polianka.LowBatchCTest do
  use ExUnit.Case, async: false

  alias Polianka.Capture.Classifier
  alias Polianka.CLI.Hub
  alias Polianka.Search.Indexer
  alias PoliankaWeb.Ptable
  alias PoliankaWeb.Read.Timeline

  test "pi-hub picks the deepest topic folder that contains the cwd" do
    roots = [
      %{"topic" => "t1", "topic_name" => "outer", "folder" => "/w/proj"},
      %{"topic" => "t2", "topic_name" => "inner", "folder" => "/w/proj/sub"}
    ]

    assert {:ok, %{"topic" => "t2"}} = Hub.pick_root(roots, "/w/proj/sub/x", nil)
    assert {:ok, %{"topic" => "t1"}} = Hub.pick_root(roots, "/w/proj/other", nil)

    same = roots ++ [%{"topic" => "t3", "topic_name" => "twin", "folder" => "/w/proj/sub"}]
    assert {:error, "several topics live here" <> _, 2} = Hub.pick_root(same, "/w/proj/sub", nil)
  end

  test "a placeholder inside the agent text does not take Lili's message" do
    prompt =
      Classifier.build_prompt(Classifier.template(), %{
        message: "REAL MESSAGE",
        context: "agent says {{message}} here",
        entries: []
      })

    assert prompt.user =~ "agent says {{message}} here"
    assert length(String.split(prompt.user, "REAL MESSAGE")) == 2
  end

  test "an ask whose options are plain strings is indexed" do
    ev = %{
      "type" => "ask.created",
      "id" => "e1",
      "payload" => %{"id" => "a1", "takeaway" => "pick", "options" => ["alpha-opt", "beta-opt"], "questions" => []}
    }

    assert [{:put, doc}] = Indexer.event(ev)
    assert doc.body =~ "alpha-opt"
  end

  test "a column format with a large precision does not crash" do
    assert is_binary(Ptable.fmt_number(3.14159, ".99g"))
    assert is_binary(Ptable.fmt_number(3.14159, ".50e"))
  end

  test "failed logins are counted without touching persistent_term" do
    PoliankaWeb.Account.reset_limits()
    for i <- 1..1_100, do: PoliankaWeb.Account.failed({"ip", "u#{i}"})
    assert PoliankaWeb.Account.failed_count() > 0
    for _ <- 1..5, do: PoliankaWeb.Account.failed(:k)
    assert PoliankaWeb.Account.limited?(:k)
    PoliankaWeb.Account.succeeded(:k)
    refute PoliankaWeb.Account.limited?(:k)
    assert :persistent_term.get({PoliankaWeb.Account, :fails}, :none) == :none
    PoliankaWeb.Account.reset_limits()
  end

  test "parallel failed logins are all counted and the table is created once" do
    PoliankaWeb.Account.reset_limits()

    1..200
    |> Enum.map(fn _ -> Task.async(fn -> PoliankaWeb.Account.failed({"par", "u"}) end) end)
    |> Task.await_many()

    assert PoliankaWeb.Account.failed_count() == 200
    assert :ets.info(:polianka_login_fails, :type) == :duplicate_bag
    PoliankaWeb.Account.reset_limits()
  end

  test "float ms timestamps sort like the same instant in seconds" do
    assert Timeline.tkey(1_700_000_000_000.0) == Timeline.tkey(1_700_000_000)
    assert Timeline.tkey("1700000000000.5") > Timeline.tkey(1_700_000_000)
    assert Timeline.tkey(1_700_000_000.5) == 1_700_000_000.5
  end

  test "the host restart count starts over after an hour of quiet" do
    alias Polianka.Edge.Runtime.Roots
    st = %{host_fails: %{}, o: [hosts_retry_ms: 0]}
    st = Enum.reduce(1..4, st, fn _, st -> Roots.hosts_died(st, "t1", :boom) end)
    assert {4, _} = st.host_fails["t1"]
    # four failures: the fourth got no retry
    assert_receive {:restart_hosts, "t1"}, 500
    assert_receive {:restart_hosts, "t1"}, 500
    assert_receive {:restart_hosts, "t1"}, 500
    refute_receive {:restart_hosts, "t1"}, 100

    old = %{st | host_fails: %{"t1" => {4, System.monotonic_time(:millisecond) - 3_700_000}}}
    st = Roots.hosts_died(old, "t1", :boom)
    assert {1, _} = st.host_fails["t1"]
    assert_receive {:restart_hosts, "t1"}, 500
  end
end
