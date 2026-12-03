defmodule Polianka.Edge.SwitchTruthTest do
  # The row stores the level jcode runs, never the level asked for, and a switch jcode has not taken yet (the session
  # is busy) is not stored at all: the row keeps what jcode runs until its next request applies the pick.
  use ExUnit.Case, async: true

  alias Polianka.Edge.Runtime.{EffortResend, Mirror, SyncRpc}
  alias Polianka.Edge.SessionTable
  alias Polianka.Edge.TopicEdge.Calls
  alias Polianka.EdgeStore
  alias Polianka.Jcode.Effort

  @model "anthropic/claude-haiku-5-5"

  # the session module of the edge: what the edge sends to jcode goes to the test that registered the session id
  defmodule FakeSession do
    @moduledoc false
    def request(sid, body) do
      send(:persistent_term.get({__MODULE__, sid}), {:requested, sid, body})
      {:ok, %{}}
    end
  end

  defp recorder, do: fn fields, origin -> send(self(), {:store, fields, origin}) end

  defp thinking(req_reply, level, store \\ recorder()) do
    SyncRpc.req_thinking(fn _ -> req_reply end, level, %{"model" => @model}, %{store: store}, "pick", @model)
  end

  test "a minimal pick that jcode runs as low is stored as low, with the level jcode applied" do
    # jcode (Anthropic) refuses minimal: the set falls back to low and answers ok
    anthropic = fn
      %{req: "set_reasoning_effort", effort: "minimal"} -> {:error, "unsupported effort minimal"}
      %{req: "set_reasoning_effort"} -> {:ok, %{}}
    end

    res = SyncRpc.req_thinking(anthropic, "minimal", %{"model" => @model}, %{store: recorder()}, "pick", @model)

    assert res["accepted"] == true
    assert res["level"] == "low"
    assert_received {:store, %{"model" => @model, "thinking" => "low"}, "pick"}
  end

  test "an accepted pick is stored as the level it asked for" do
    res = thinking({:ok, %{}}, "high")

    assert res["level"] == "high"
    assert_received {:store, %{"thinking" => "high"}, "pick"}
  end

  test "a pick that waits for a busy session is answered queued and is not stored" do
    res = thinking({:error, :timeout}, "high")

    assert res["queued"] == true
    assert res["applies"] == "next_request"
    refute_received {:store, _, _}
  end

  test "a refused pick is not stored" do
    res = thinking({:error, "effort xhigh refused"}, "xhigh")

    assert res["accepted"] != true
    refute_received {:store, _, _}
  end

  test "a model switch that waits for a busy session is queued and leaves the row unchanged" do
    req = fn
      %{req: "set_reasoning_effort"} -> {:error, :timeout}
      _ -> {:ok, %{}}
    end

    base = %{"model" => @model, "applies" => "next_request", "queued" => true}
    ctx = %{store: recorder(), stored: %{"thinking" => "high"}}
    res = SyncRpc.after_model(base, %{}, req, ctx)

    assert res["queued"] == true
    refute_received {:store, _, _}
  end

  test "a model switch with no pick keeps the stored level when the new model supports it" do
    req = fn _ -> {:ok, %{}} end
    ctx = %{store: recorder(), stored: %{"thinking" => "xhigh"}}
    res = SyncRpc.after_model(%{"model" => @model}, %{}, req, ctx)

    assert res["level"] == elem(Effort.resolve("xhigh", @model), 0)
    assert_received {:store, %{"model" => @model}, "model_switch"}
  end

  describe "a pick through the topic edge" do
    setup do
      dir = Path.join(System.tmp_dir!(), "switch_truth_#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      db = EdgeStore.open(Path.join(dir, "runtime.db"))
      on_exit(fn -> File.rm_rf(dir) end)
      # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
      tab = :"switch_truth_tab_#{System.unique_integer([:positive])}"
      {:ok, pid} = SessionTable.start_link(table: tab, db: db)

      :ok =
        SessionTable.put(pid, %{
          "id" => "s1",
          "topic" => "t1",
          "status" => "live",
          "model" => @model,
          "thinking" => "xhigh"
        })

      me = self()
      publish = fn sid, topic, ev -> send(me, {:event, sid, topic, ev}) end
      {:ok, st: %{stab: tab, stab_pid: pid, topic: "t1", o: %{publish: publish}, roots: %{}}}
    end

    test "the session.effort log names the model the session runs after the pick, not the one before", %{st: st} do
      choice = %{"model" => "anthropic/claude-sonnet-5-5", "thinking" => "high"}

      assert {:reply, :ok, _} = Calls.call({:stored_choice, "s1", choice, "pick"}, nil, st)

      assert_received {:event, "s1", "t1", %{"type" => "session.effort", "payload" => payload}}
      assert payload["model"] == "anthropic/claude-sonnet-5-5"
      assert payload["effort"] == "high"
      assert payload["origin"] == "pick"
    end

    test "a relaunched daemon that reports another level gets the stored one again, once", %{st: st} do
      :persistent_term.put({FakeSession, "s1"}, self())
      st = %{st | o: Map.put(st.o, :session, FakeSession)}

      st = EffortResend.seen(st, "s1", :reconcile, nil)
      st = EffortResend.seen(st, "s1", :report, "medium")

      assert_receive {:requested, "s1", body}, 2000
      assert Polianka.Harness.H.setting(body) == "xhigh"
      assert_receive {:event, "s1", "t1", %{"type" => "session.effort", "payload" => %{"origin" => "reconcile"}}}, 2000

      # a level jcode clamps to something else is reported again: no second send
      EffortResend.seen(st, "s1", :report, "high")
      refute_receive {:requested, _, _}, 200
      assert Mirror.row(st, "s1")["thinking"] == "xhigh"
    end

    test "reports that already match keep the session armed for the one that does not", %{st: st} do
      :persistent_term.put({FakeSession, "s1"}, self())
      st = %{st | o: Map.put(st.o, :session, FakeSession)}

      st = EffortResend.seen(st, "s1", :reconcile, nil)
      st = EffortResend.seen(st, "s1", :report, "xhigh")
      refute_receive {:requested, _, _}, 200

      EffortResend.seen(st, "s1", :report, "medium")
      assert_receive {:requested, "s1", _}, 2000
    end

    test "a queued pick cancels the resend and the next report clears the mark", %{st: st} do
      :persistent_term.put({FakeSession, "s1"}, self())
      st = %{st | o: Map.put(st.o, :session, FakeSession)}

      st = EffortResend.queued(st, "s1")
      st = EffortResend.seen(st, "s1", :reconcile, nil)
      st = EffortResend.seen(st, "s1", :report, "medium")
      refute_receive {:requested, _, _}, 200
      assert Mirror.row(st, "s1")["pick_queued"] == nil

      # the mark is gone: a later reconcile resends again
      st = EffortResend.seen(st, "s1", :reconcile, nil)
      EffortResend.seen(st, "s1", :report, "medium")
      assert_receive {:requested, "s1", _}, 2000
    end

    test "a blank stored level is never sent, and a report without a relaunch does nothing", %{st: st} do
      :persistent_term.put({FakeSession, "s1"}, self())
      st = %{st | o: Map.put(st.o, :session, FakeSession)}

      EffortResend.seen(st, "s1", :report, "medium")
      refute_receive {:requested, _, _}, 200

      {:ok, _} = SessionTable.merge(st.stab_pid, "s1", %{"thinking" => ""})
      st = EffortResend.seen(st, "s1", :reconcile, nil)
      EffortResend.seen(st, "s1", :report, "medium")
      refute_receive {:requested, _, _}, 200
    end
  end
end
