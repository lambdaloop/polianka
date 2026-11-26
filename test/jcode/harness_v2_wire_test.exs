defmodule Polianka.Jcode.HarnessV2WireTest do
  use ExUnit.Case, async: true
  alias Polianka.Harness.Jcode.{Acks, Hello}

  @tools %{"custom" => [%{"name" => "ask_user"}, %{"name" => "lookup"}, %{"name" => "hub_spawn", "timeout_ms" => 5}]}

  test "timeout_ms is stamped only with tool_timeouts granted and harness_v2_tools offered" do
    t = Hello.with_timeouts(@tools, ["tool_timeouts"], ["harness_v2_tools"])
    assert [%{"timeout_ms" => 3_600_000}, %{"timeout_ms" => 300_000}, %{"timeout_ms" => 5}] = t["custom"]
    assert Hello.with_timeouts(@tools, [], ["harness_v2_tools"]) == @tools
    assert Hello.with_timeouts(@tools, ["tool_timeouts"], []) == @tools
    assert Hello.with_timeouts(%{"gate" => true}, ["tool_timeouts"], ["harness_v2_tools"]) == %{"gate" => true}
  end

  test "attach carries resume_after only with event_seq granted" do
    assert Hello.attach("s", 7, ["event_seq"]) == %{req: "attach_session", session_id: "s", resume_after: 7}
    assert Hello.attach("s", 7, []) == %{req: "attach_session", session_id: "s"}
    assert Hello.attach("s", nil, ["event_seq"]) == %{req: "attach_session", session_id: "s"}
  end

  test "event seq is tracked on v2 only and never goes back" do
    v2 = Acks.connected(%{}, %{branch: :v2, granted: ["msg_ids", "call_ids_v2"]})
    assert Acks.call_ids_v2?(v2)
    assert %{jcode_seq: 5} = v2 |> Acks.seq(%{"seq" => 5}) |> Acks.seq(%{"seq" => 3})
    refute Map.has_key?(Acks.seq(Acks.connected(%{}, %{}), %{"seq" => 5}), :jcode_seq)
    refute Acks.call_ids_v2?(Acks.connected(%{}, %{}))
  end
end
