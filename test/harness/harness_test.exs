defmodule Polianka.HarnessTest do
  use ExUnit.Case, async: true
  alias Polianka.Harness
  alias Polianka.Harness.{H, Jcode}
  alias Polianka.Test.HarnessFake, as: Fake

  @groups [Harness, Harness.Wire, Harness.Session, Harness.Control, Harness.Models, Harness.Home]

  defp callbacks, do: for(g <- @groups, cb <- g.behaviour_info(:callbacks), do: {g, cb})

  test "Jcode implements every callback of every harness group" do
    Code.ensure_loaded!(Jcode)

    for {g, {name, arity}} <- callbacks() do
      assert function_exported?(Jcode, name, arity), "Jcode missing #{inspect(g)}.#{name}/#{arity}"
    end
  end

  test "the fake harness implements every callback of every harness group" do
    Code.ensure_loaded!(Fake)

    for {g, {name, arity}} <- callbacks() do
      assert function_exported?(Fake, name, arity), "Fake missing #{inspect(g)}.#{name}/#{arity}"
    end
  end

  test "the dispatcher has one function for every callback (a default argument may widen it)" do
    Code.ensure_loaded!(H)
    exported = H.__info__(:functions)

    for {g, {name, arity}} <- callbacks() do
      assert Enum.any?(exported, fn {n, a} -> n == name and a >= arity - 2 and a <= arity end),
             "H missing #{inspect(g)}.#{name}/#{arity}"
    end
  end

  test "dispatcher routes to the configured implementation" do
    assert Harness.impl() == Jcode
  end

  describe "Jcode request bodies" do
    test "control bodies are the wire requests the runtime used to spell" do
      assert H.abort() == %{req: "cancel"}
      assert H.abort("lili") == %{req: "cancel", stopped_by: "lili"}
      assert H.steer_text("hi", false) == %{req: "soft_interrupt", content: "hi", urgent: false}
      assert H.clear() == %{req: "clear"}
      assert H.cancel_all_queued() == %{req: "cancel_soft_interrupts"}
      assert H.set_model("claude:x") == %{req: "set_model", model: "claude:x"}
      assert H.set_effort("low") == %{req: "set_reasoning_effort", effort: "low"}
      assert H.compact() == %{req: "compact"}
      assert H.history() == %{req: "get_history"}
      assert H.send_quiet("n") == %{req: "send_message", content: "n", no_reply: true}
    end

    test "kind and setting read the bodies back" do
      assert H.kind(H.abort()) == :abort
      assert H.kind(H.set_model("m")) == :set_model
      assert H.kind(H.set_effort("low")) == :set_effort
      assert H.kind(H.cancel_all_queued()) == :cancel_all_queued
      assert H.kind(%{req: "cancel_soft_interrupts", client_ids: ["a"]}) == :cancel_queued
      assert H.kind(H.compact()) == :other
      assert H.setting(H.set_model("m")) == "m"
      assert H.setting(H.set_effort("low")) == "low"
      assert H.setting(H.compact()) == nil
    end

    test "session bodies carry the jcode session id" do
      assert Jcode.Requests.steer_body(%{jsid: "j"}, %{"text" => "x", "actor" => "human"}, %{urgent: true}).session_id ==
               "j"
    end
  end
end

defmodule Polianka.HarnessFakeDispatchTest do
  # swaps the global :harness env, so it runs alone
  use ExUnit.Case, async: false
  alias Polianka.Harness
  alias Polianka.Harness.H
  alias Polianka.Test.HarnessFake, as: Fake

  describe "with the fake installed" do
    setup do
      prev = Application.fetch_env(:polianka, :harness)
      Application.put_env(:polianka, :harness, Fake)

      on_exit(fn ->
        case prev do
          {:ok, v} -> Application.put_env(:polianka, :harness, v)
          :error -> Application.delete_env(:polianka, :harness)
        end
      end)
    end

    test "every dispatcher function reaches the fake, none reaches jcode" do
      assert Harness.impl() == Fake
      d = %{conn: :c, jsid: "j", id: "s"}

      assert H.send(d, %{"text" => "x"}) == :ok
      assert H.steer(d, %{}) == :ok
      assert H.tool_result(d, "c1", "out", "boom") == :ok
      assert H.cancel_queued(d, ["a"]) == :ok
      assert H.pause(:c) == :ok
      assert H.edge_id() == :ok
      assert H.reap("/run") == :ok

      assert [
               {:send, [^d, _]},
               {:steer, [^d, %{}, %{}]},
               {:tool_result, [^d, "c1", "out", "boom"]},
               {:cancel_queued, [^d, ["a"]]},
               {:pause, [:c]},
               {:edge_id, []},
               {:reap, ["/run"]}
             ] = Fake.calls()
    end

    test "control bodies survive a round trip through the fake's kind and setting" do
      assert H.kind(H.set_model("p:m")) == :set_model
      assert H.setting(H.set_model("p:m")) == "p:m"
      assert H.kind(H.set_effort("high")) == :set_effort
      assert H.kind(H.abort("lili")) == :abort
      assert {"lili", _} = H.pop_stopped_by(H.abort("lili"))
      assert H.kind(H.cancel_all_queued()) == :cancel_all_queued
      assert H.kind(H.compact()) == :other
      assert H.steer_urgent?(%{"actor" => "human"})
    end
  end
end
