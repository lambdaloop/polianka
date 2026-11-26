defmodule Polianka.Session.AnswerRefTest do
  use ExUnit.Case, async: true

  alias Polianka.Session.Server

  # bugs.md #6: an answer resolves only the jcode ask call its card is linked to
  defp d, do: %{id: "s1", jsid: "j1", daemon_epoch: "e1", conn: self(), ask: "sdk-7"}

  test "an answer to an unrelated card leaves the pending ask open" do
    assert {:keep_state_and_data, [{:reply, :f, {:error, :other_question}}]} =
             Server.handle_event({:call, :f}, {:answer, "yes", "a_other"}, :waiting_ask, d())

    assert {:keep_state_and_data, [{:reply, :f, {:error, :other_question}}]} =
             Server.handle_event({:call, :f}, {:answer, "yes", nil}, :waiting_ask, d())

    refute_received {:"$gen_cast", _}
  end

  test "the card emitted for the call resolves exactly that call" do
    card =
      Server.ask_card(d(), "sdk-7", %{
        "name" => "polianka_ask",
        "input" => %{"question" => "which?", "options" => ["A", "B"]}
      })

    assert card["call_id"] == "j1/e1/sdk-7"
    assert card["id"] == Server.ask_card_id("j1/e1/sdk-7")
    assert [%{"id" => "A"}, %{"id" => "B"}] = card["options"]

    for ref <- [card["id"], card["call_id"], "sdk-7"] do
      assert {:next_state, :working, %{ask: nil}, [{:reply, :f, :ok}]} =
               Server.handle_event({:call, :f}, {:answer, "B", ref}, :waiting_ask, d())

      assert_received {:"$gen_cast", {:send, %{req: "tool_result", call_id: "sdk-7", output: "B"}}}
    end
  end

  test "a card id from another call or daemon epoch does not match" do
    other = Server.ask_card_id("j1/e0/sdk-7")

    assert {_, [{:reply, :f, {:error, :other_question}}]} =
             Server.handle_event({:call, :f}, {:answer, "x", other}, :waiting_ask, d())

    assert {_, [{:reply, :f, {:error, :no_question}}]} =
             Server.handle_event({:call, :f}, {:answer, "x", "sdk-7"}, :working, d())
  end
end
