defmodule Polianka.Edge.SettleSwitchTest do
  # What the hub shows after jcode answers a live model or effort switch (Models.settle_switch): a timeout is a pending
  # switch, a refusal is read back from jcode so a refused pick does not stay on the row, and jcode's none is off.
  use ExUnit.Case, async: true

  alias Polianka.Edge.Runtime.Models
  alias Polianka.Edge.Runtime.Rpc
  alias Polianka.Harness.H
  alias Polianka.Jcode.Effort

  test "settle_keep: an accepted switch takes no read-back thinking, a refused one takes what jcode runs" do
    assert Models.settle_keep("set_model", %{"accepted" => true}) == ["model"]
    assert Models.settle_keep("set_thinking_level", %{"accepted" => true}) == []
    assert Models.settle_keep("set_model", %{"accepted" => false, "error" => "x"}) == ["model", "thinking"]
    assert Models.settle_keep("set_thinking_level", %{"accepted" => false}) == ["thinking"]
  end

  defmodule Connecting do
    def call(_sid, _body, _ms), do: {:error, {:not_connected, :connecting}}
  end

  defmodule Connected do
    def call(_sid, _body, _ms), do: {:ok, %{"routes" => []}}
  end

  defmodule Busy do
    def call(_sid, _body, _ms), do: {:error, :timeout}
  end

  defmodule Unstarted do
    # the session process is not registered yet: the gen_statem call exits and Session.Server.call answers unavailable
    def call(_sid, _body, _ms), do: {:error, {:unavailable, {:noproc, {:gen_statem, :call, []}}}}
  end

  defmodule Booting do
    # answers unavailable for two calls, then connected
    def call(_sid, _body, _ms) do
      n = Process.get(:booting_calls, 0)
      Process.put(:booting_calls, n + 1)
      if n < 2, do: {:error, {:unavailable, :noproc}}, else: {:ok, %{"routes" => []}}
    end
  end

  test "a timeout is queued, a reply is applied, any other error is a refusal" do
    assert Models.switch_outcome({:error, :timeout}) == :queued
    assert Models.switch_outcome({:ok, %{}}) == :applied
    assert Models.switch_outcome(:ok) == :applied
    assert {:refused, why} = Models.switch_outcome({:error, "effort xhigh refused"})
    assert why =~ "xhigh"
  end

  test "the read back takes jcode's model as a spec and its effort as a level" do
    attrs =
      Models.readback_attrs(%{
        "model" => "claude-sonnet-5-5",
        "provider" => "anthropic",
        "reasoning_effort" => "none"
      })

    assert attrs["thinking"] == "off"
    assert attrs["model"] == H.model_spec(H.provider_key("anthropic"), "claude-sonnet-5-5")
  end

  test "what jcode does not report is left out of the read back" do
    assert Models.readback_attrs(%{"model" => "unknown"}) == %{}
    assert Models.readback_attrs(%{"reasoning_effort" => nil}) == %{}
    assert Models.readback_attrs(%{}) == %{}
    assert Models.readback_attrs(%{"reasoning_effort" => "high"}) == %{"thinking" => "high"}
  end

  test "a session that is still connecting is detected, a connected or busy one is not" do
    starting = %{"status" => "starting"}
    assert Rpc.connecting?(Connecting, "s1", starting)
    refute Rpc.connecting?(Connected, "s1", starting)
    refute Rpc.connecting?(Busy, "s1", starting)
  end

  test "a session whose process is not registered yet counts as connecting only while its row is starting" do
    assert Rpc.connecting?(Unstarted, "s1", %{"status" => "starting"})
    refute Rpc.connecting?(Unstarted, "s1", %{"status" => "idle"})
  end

  test "a wait for a starting session keeps asking until its process registers, then answers" do
    Process.put(:booting_calls, 0)
    deadline = System.monotonic_time(:millisecond) + 5_000
    assert {:ok, _} = Rpc.call_when_connected(Booting, "s1", %{req: "list_models"}, deadline, true)
    assert Process.get(:booting_calls) == 3
  end

  test "without the wait flag an unregistered session still answers at once" do
    deadline = System.monotonic_time(:millisecond) + 5_000
    assert {:error, {:unavailable, _}} = Rpc.call_when_connected(Unstarted, "s1", %{req: "list_models"}, deadline)
  end

  test "the session server answers unavailable for an id with no running session" do
    id = "no-such-session-#{System.unique_integer([:positive])}"
    assert {:error, {:unavailable, _}} = Polianka.Session.Server.call(id, %{req: "get_runtime_info"}, 500)
  end

  test "jcode's none is off everywhere the hub shows a level" do
    assert Effort.from_wire("none") == "off"
    assert Effort.from_wire("high") == "high"
    assert Effort.from_wire(nil) == nil
  end
end
