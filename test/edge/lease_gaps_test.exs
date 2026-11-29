defmodule Polianka.Edge.LeaseGapsTest do
  # every path that starts or wakes a session or root must check the topic's lease first: with no lease
  # (no jcode attached) a boot, a launch, a root's message or an access restart does nothing
  use ExUnit.Case, async: true
  alias Polianka.Edge.Runtime.{Launch, Lease, Mirror, Roots}
  alias Polianka.Edge.TopicEdge.{Boot, State}

  defmodule FakeMessenger do
    def send_message(sid, text), do: {:sent, sid, text}
  end

  setup do
    inst = :"lease_gaps_#{System.unique_integer([:positive])}"
    :ets.new(Mirror.mirror_table(inst), [:named_table, :public, :set])
    %{inst: inst}
  end

  test "a boot with no lease starts no root, reattaches no session and launches nothing", %{inst: inst} do
    manager = %{"id" => "m1", "topic" => "gap-boot", "role" => "manager", "cwd" => "/nonexistent"}
    st = %{State.new(%{o: [], topic: "gap-boot"}) | inst: inst, boot_roots: [manager]}

    st2 = Boot.boot_children(st)

    assert st2.unattached_boot
    assert st2.roots == %{}
    assert st2.io == st.io
    assert st2.boot_roots == [manager]
    refute st2.booted
  end

  test "a launch while the topic is not attached is skipped and the session is left alone", %{inst: inst} do
    st = %{topic: "gap-launch", inst: inst}
    s = %{"id" => "s9", "topic" => "gap-launch", "role" => "worker"}

    assert Launch.launch(st, s, true) == st
    refute Lease.attached?(st)
  end

  test "a root's message goes out only while the topic's jcode is attached", %{inst: inst} do
    st = %{topic: "gap-root", inst: inst}

    assert {:error, reason} = Roots.root_deliver(FakeMessenger, "gap-root", inst, "s1", "hi", "default")
    assert reason == Lease.not_running()

    {false, _} = Lease.attach(st)
    assert {:sent, "s1", "hi"} = Roots.root_deliver(FakeMessenger, "gap-root", inst, "s1", "hi", "default")
  end

  test "a lapsed lease refuses a root's message even after an earlier attach", %{inst: inst} do
    {false, st} = Lease.attach(%{topic: "gap-lapse", inst: inst})
    Lease.clear(st)

    assert {:error, _} = Roots.root_deliver(FakeMessenger, "gap-lapse", inst, "s2", "late", "default")
  end
end
