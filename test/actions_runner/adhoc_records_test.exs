defmodule Polianka.Actions.AdhocRecordsTest do
  # hub_action asks through the records `adhoc` kind (records mode "new"): card, decision, one run, result
  use ExUnit.Case, async: false
  @moduletag :tmp_dir
  @moduletag :capture_log

  import Polianka.Records.ReconcilerKit

  alias Polianka.Actions.Server
  alias Polianka.Edge.Runtime.Hosts
  alias Polianka.Records.{Requests, Store, Switch}
  alias Polianka.Records.Requests.Adhoc

  @deploy %{"deploy" => %{"run" => "echo deploying {target}", "args" => %{"target" => %{"enum" => ["ext", "hub"]}}}}
  @req %{"name" => "deploy", "args" => %{"target" => "ext"}, "why" => "ship"}

  setup %{tmp_dir: dir} do
    topic = "t_adhoc_#{System.unique_integer([:positive])}"
    store = start_store(:event_store)
    File.mkdir_p!(Path.join(dir, ".pi"))
    File.write!(Path.join(dir, ".pi/hub.json"), JSON.encode!(%{"actions" => @deploy}))
    %{topic: topic, store: store, dir: dir}
  end

  defp new!(store, topic), do: {:ok, _} = Switch.set(store, "lili", "adhoc", topic, "new")

  defp runner(store, topic),
    do: start_runner(store, reconciler: Adhoc, kinds: ["adhoc"], owner: Requests.owner(topic), state: %{store: store})

  defp start(dir, topic, store) do
    me = self()

    deps = %{
      emit: fn t, n, p, tk -> send(me, {:ev, t, n, p, tk}) end,
      note: fn sid, text, wake -> send(me, {:note, sid, text, wake}) end,
      manager_line: fn _sid, _text -> :ok end,
      post: fn _attrs, _s -> nil end,
      who: fn
        "s1" -> %{name: "worker-1", mode: "build"}
        _ -> nil
      end,
      env: fn -> [] end,
      requests_store: store
    }

    start_supervised!(
      {Server,
       repo: dir,
       rt_dir: Path.join(dir, "rt"),
       dev_dir: Path.join(dir, "dev"),
       root_sid: "root",
       topic: topic,
       deps: deps,
       name: Hosts.actions_name(topic)}
    )
  end

  defp wait_note(sid, re, seen \\ []) do
    receive do
      {:note, ^sid, text, _} -> if text =~ re, do: text, else: wait_note(sid, re, [text | seen])
    after
      15_000 -> flunk("no note for #{sid} matching #{inspect(re)}; saw #{inspect(Enum.reverse(seen))}")
    end
  end

  defp card_for(rid) do
    receive do
      {:ev, "ask.created", "s1", %{"request" => ^rid} = ask, _} -> ask
    after
      10_000 -> flunk("no card for request #{rid}")
    end
  end

  test "new mode: the ask is a request record, Lili's card decides it, it runs once, the result lands", ctx do
    %{dir: dir, topic: t, store: s} = ctx
    new!(s, t)
    runner(s, t)
    srv = start(dir, t, s)

    assert {:ok, %{details: d, terminate: true}} = Server.request(srv, "s1", @req)
    assert %{"id" => rid, "kind" => "adhoc"} = d
    card = card_for(rid)
    assert Enum.map(card["options"], & &1["id"]) == ~w(approve reject)
    # the default approval mode routes action cards to the manager; Lili may always decide
    assert await_request_state(s, "adhoc", rid, "accepted").reason =~ "waiting for"

    :ok = Server.answer(srv, card["id"], %{"by" => "human", "option" => "approve"})
    wait_note("s1", ~r/deploy ext ✓ done/)
    done = await_request_state(s, "adhoc", rid, "done")
    assert done.data["result"]["outcome"] == "ok"

    ask = Store.get(s, "adhoc", rid, "request")
    # once: the same request id asked again finds its run, never a second one
    assert {:ok, %{"run" => run_id}} = Server.run_approved(ask, ask.data["effect_key"])
    assert [%{"id" => ^run_id, "request" => ^rid}] = Server.snapshot(srv).runs
  end

  test "new mode: Lili rejects, the request is cancelled and the requester is told", ctx do
    %{dir: dir, topic: t, store: s} = ctx
    new!(s, t)
    runner(s, t)
    srv = start(dir, t, s)

    {:ok, %{details: %{"id" => rid}}} = Server.request(srv, "s1", @req)
    card = card_for(rid)
    await_request_state(s, "adhoc", rid, "accepted")
    :ok = Server.answer(srv, card["id"], %{"by" => "human", "option" => "reject", "text" => "no"})
    assert wait_note("s1", ~r/Lili rejected/) =~ "\"no\""
    assert await_request_state(s, "adhoc", rid, "cancelled").reason =~ "rejected by lili"
    assert Server.snapshot(srv).runs == []
  end

  test "new mode: a grant option is refused on a request card", ctx do
    %{dir: dir, topic: t, store: s} = ctx
    new!(s, t)
    runner(s, t)
    srv = start(dir, t, s)

    {:ok, %{details: %{"id" => rid}}} = Server.request(srv, "s1", @req)
    card = card_for(rid)
    assert {:error, :unknown_option} = Server.answer(srv, card["id"], %{"by" => "human", "option" => "grant_topic"})
  end

  test "old mode is unchanged: a plain card, no request record", ctx do
    %{dir: dir, topic: t, store: s} = ctx
    srv = start(dir, t, s)
    assert {:ok, %{details: %{"ask" => a}}} = Server.request(srv, "s1", @req)
    assert_receive {:ev, "ask.created", "s1", ask, _}
    refute Map.has_key?(ask, "request")
    :ok = Server.answer(srv, a, %{"by" => "human", "option" => "approve"})
    wait_note("s1", ~r/deploy ext ✓ done/)
    assert Store.list(s, kinds: ["adhoc"]) == []
  end

  test "a records store that cannot be reached falls back to the old card", ctx do
    %{dir: dir, topic: t} = ctx
    dead = spawn(fn -> :ok end)
    srv = start(dir, t, dead)
    assert {:ok, %{details: %{"ask" => _}}} = Server.request(srv, "s1", @req)
    assert_receive {:ev, "ask.created", "s1", ask, _}
    refute Map.has_key?(ask, "request")
  end
end
