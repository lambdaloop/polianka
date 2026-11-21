defmodule Polianka.ProtocolTest do
  use ExUnit.Case, async: true
  alias Polianka.Protocol

  test "validate_schema checks an inline schema" do
    s = %{
      "type" => "object",
      "required" => ["text"],
      "properties" => %{"text" => %{"type" => "string"}, "n" => %{"type" => "integer"}},
      "additionalProperties" => false
    }

    assert :ok = Protocol.validate_schema(s, %{"text" => "hi", "n" => 1})
    assert {:error, _} = Protocol.validate_schema(s, %{"n" => 1})
    assert {:error, _} = Protocol.validate_schema(s, %{"text" => 3})
    assert {:error, _} = Protocol.validate_schema(s, %{"text" => "hi", "x" => 1})
    # atom keys in the schema are accepted
    assert :ok = Protocol.validate_schema(%{type: "string"}, "x")
    assert :ok = Protocol.validate_schema(true, %{"any" => 1})
  end
end
