defmodule PoliankaWeb.SlimReadsTest do
  use ExUnit.Case, async: false
  alias PoliankaWeb.Read

  test "slim_ask keeps only the report fields and cuts answered bodies" do
    long = String.duplicate("x", 5_000)

    a = %{
      "id" => "a1",
      "status" => "answered",
      "body" => long,
      "takeaway" => "t",
      "junk" => long,
      "answer" => %{"text" => "y"}
    }

    s = Read.slim_ask(a)
    refute Map.has_key?(s, "junk")
    assert String.length(s["body"]) < 1_600
    assert s["takeaway"] == "t"
    assert Read.slim_ask(%{"status" => "open", "body" => long})["body"] == long
    assert byte_size(:erlang.term_to_binary(s)) < byte_size(:erlang.term_to_binary(a)) / 2
  end

  test "Pages.read drops the opts arg for stubs without that arity" do
    defmodule Stub do
      def topic("t"), do: {:ok, %{manager: "m"}}
    end

    Polianka.Config.put_test(:test_web_read, Stub)
    on_exit(fn -> Polianka.Config.delete_test(:test_web_read) end)
    assert {:ok, %{manager: "m"}} = PoliankaWeb.HomeLive.Pages.read(:topic, ["t", [slim: true]])
    assert {:ok, %{manager: "m"}} = PoliankaWeb.Components.Data.read(:topic, ["t", [slim: true]])
  end
end
