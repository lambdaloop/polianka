defmodule Polianka.Tools.Hub.ApproveRecordTest do
  # A manager's answer to an access card must carry the card's record, as a Lili answer does. Without it the edge
  # sees no irreversible_class, sends the answer as plain text, and the approved grant is never applied.
  use ExUnit.Case, async: true

  alias Polianka.Tools.Hub.Delegation
  alias Polianka.Topic.NativeAnswer

  @ask %{
    "id" => "a_1",
    "session" => "s_kid",
    "node" => "n_kid",
    "kind" => "question",
    "status" => "open",
    "takeaway" => "Allow write access to src",
    "irreversible_class" => "access",
    "access" => %{"op" => "request", "add" => %{"write" => ["src/**"]}},
    "options" => [%{"id" => "allow"}, %{"id" => "deny"}],
    "projection_only" => "dropped"
  }

  test "a manager's answer to an access card carries the card record, so the edge runs the grant" do
    r = %{id: "a_1", option: "allow", asker: "s_kid", record: NativeAnswer.ask_record(@ask)}

    cmd = Delegation.approve_command(%{topic: "t_1"}, r)

    assert cmd["op"] == "answer_ask"
    assert cmd["topic"] == "t_1"
    assert cmd["session"] == "s_kid"
    assert cmd["ask"] == "a_1"
    assert cmd["option"] == "allow"
    assert cmd["args"]["actor"] == "manager"
    assert cmd["args"]["ask_record"]["irreversible_class"] == "access"
    assert cmd["args"]["ask_record"]["access"]["op"] == "request"
    refute Map.has_key?(cmd["args"]["ask_record"], "projection_only")
  end
end
