defmodule Polianka.Tools.Hub.AskSupersedeTest do
  @moduledoc "B031: hub_ask supersedes cancels the old ask, so only whoever may cancel it may name it."
  use ExUnit.Case, async: false
  alias Polianka.Projection
  alias Polianka.Test.ToolHost

  @moduletag :tmp_dir
  @topic "tp_super"
  @root "s_root"

  setup %{tmp_dir: dir} do
    ToolHost.boot(dir)
    ToolHost.topic(@topic, @root, name: "t", folder: "/w", settings: %{})
    :ok
  end

  defp ask(n, sid, extra \\ %{}) do
    ToolHost.call(
      @topic,
      n,
      "hub_ask",
      Map.merge(%{"takeaway" => "t#{n}", "options" => ["a", "b"], "recommended" => "a"}, extra),
      sid
    )
  end

  defp status(id) do
    ToolHost.projection(@topic) |> Projection.rows("asks") |> Enum.find(&(&1["id"] == id)) |> Map.get("status")
  end

  test "another session cannot cancel a peer's ask by superseding it" do
    r = ask(1, "s_a")
    assert r["ok"], inspect(r)
    id = r["details"]["ask"]

    r2 = ask(2, "s_b", %{"supersedes" => id})
    refute r2["ok"]
    assert r2["text"] =~ "not your ask"
    assert status(id) == "open"
  end

  test "the ask's own session and the topic root may supersede it" do
    id1 = ask(1, "s_a")["details"]["ask"]
    assert ask(2, "s_a", %{"supersedes" => id1})["ok"]
    assert status(id1) == "cancelled"

    id2 = ask(3, "s_a")["details"]["ask"]
    assert ask(4, @root, %{"supersedes" => id2})["ok"]
    assert status(id2) == "cancelled"
  end
end
