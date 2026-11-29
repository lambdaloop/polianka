defmodule Polianka.CLI.TopicOpsTest do
  use ExUnit.Case, async: false
  alias Polianka.CLI

  defmodule Acts do
    def topic_merge_preview(into, from),
      do: {:ok, %{"plan" => %{"into" => into, "from" => from, "blockers" => []}, "hash" => "abc"}}

    def topic_merge("a", "b", "abc"), do: {:ok, %{"copied" => 3}}
    def topic_merge(_, _, _), do: {:error, :plan_changed}
    def topic_move_undo(t), do: {:ok, %{"topic" => t}}
    def topic_move_preview(t, to), do: {:ok, %{"topic" => t, "to" => to}}
    def topic_move(t, to, _hash), do: {:ok, %{"topic" => t, "to" => to}}
    def archive_topic(t), do: {:ok, %{"topic" => t, "archived" => true}}
  end

  setup do
    old = Application.get_env(:polianka, :test_web_actions)
    Application.put_env(:polianka, :test_web_actions, Acts)

    on_exit(fn ->
      if old,
        do: Application.put_env(:polianka, :test_web_actions, old),
        else: Application.delete_env(:polianka, :test_web_actions)
    end)
  end

  test "preview prints the plan and its hash, merge needs that hash" do
    assert {:print, json} = CLI.run(["topic", "preview", "merge", "a", "b"], nil)
    assert %{"hash" => "abc", "plan" => %{"from" => "b"}} = JSON.decode!(json)
    assert {:print, ~s({"copied":3})} = CLI.run(["topic", "merge", "a", "b", "abc"], nil)
    assert {:error, "topic: :plan_changed"} = CLI.run(["topic", "merge", "a", "b", "old"], nil)
  end

  test "undo, archive and bad usage" do
    assert {:print, _} = CLI.run(["topic", "undo", "move", "t1"], nil)
    assert {:print, ~s({"archived":true,"topic":"t1"})} = CLI.run(["topic", "archive", "t1"], nil)
    assert {:error, "usage:" <> _} = CLI.run(["topic", "merge", "a"], nil)
  end

  test "B099: a relative folder for move is resolved against the caller's directory, not the node's" do
    caller = "/home/someone/work"
    assert {:print, json} = CLI.run(["topic", "move", "t1", "../new/place", "h"], nil, caller, %{})
    assert %{"to" => "/home/someone/new/place"} = JSON.decode!(json)
    assert {:print, json} = CLI.run(["topic", "preview", "move", "t1", "sub"], nil, caller, %{})
    assert %{"to" => "/home/someone/work/sub"} = JSON.decode!(json)
    # an absolute folder is kept as it is
    assert {:print, json} = CLI.run(["topic", "move", "t1", "/abs/dir", "h"], nil, caller, %{})
    assert %{"to" => "/abs/dir"} = JSON.decode!(json)
  end
end
