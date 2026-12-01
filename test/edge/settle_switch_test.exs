defmodule Polianka.Edge.SettleSwitchTest do
  # What the hub shows after jcode answers a live model or effort switch (Models.settle_switch): a timeout is a pending
  # switch, a refusal is read back from jcode so a refused pick does not stay on the row, and jcode's none is off.
  use ExUnit.Case, async: true

  alias Polianka.Edge.Runtime.Models
  alias Polianka.Edge.Runtime.Rpc
  alias Polianka.Harness.H
  alias Polianka.Jcode.Effort

  defmodule Connecting do
    def call(_sid, _body, _ms), do: {:error, {:not_connected, :connecting}}
  end

  defmodule Connected do
    def call(_sid, _body, _ms), do: {:ok, %{"routes" => []}}
  end

  defmodule Busy do
    def call(_sid, _body, _ms), do: {:error, :timeout}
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
    assert Rpc.connecting?(Connecting, "s1")
    refute Rpc.connecting?(Connected, "s1")
    refute Rpc.connecting?(Busy, "s1")
  end

  test "jcode's none is off everywhere the hub shows a level" do
    assert Effort.from_wire("none") == "off"
    assert Effort.from_wire("high") == "high"
    assert Effort.from_wire(nil) == nil
  end
end
