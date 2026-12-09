defmodule Polianka.Tools.Hub.AccessDedupeTest do
  # a repeat of an access request whose card is still pending reuses that card
  use ExUnit.Case, async: false
  # these tests are about started sessions: every hub_spawn here is a start Lili asked for
  setup do: Polianka.Test.ToolHost.lili_starts()
  @moduletag :capture_log
  alias Polianka.Projection.Db
  alias Polianka.Test.ToolHost

  @moduletag :tmp_dir
  @topic "tp_dd"
  @root "s_root"

  setup %{tmp_dir: dir} do
    ToolHost.boot(dir)
    folder = Path.join(dir, "repo")
    File.mkdir_p!(folder)
    ToolHost.topic(@topic, @root, name: "dd", host: "ws1", folder: folder)
    %{h: @topic}
  end

  defp req(n), do: "01JD5Z8K7Q" <> String.pad_leading(Integer.to_string(n), 16, "0")
  defp sid(n), do: "s_" <> String.downcase(req(n))
  defp call(h, n, tool, args, from), do: ToolHost.call(h, n, tool, args, from)
  defp ask_id(r), do: r["details"]["ask"] || Regex.run(~r/a_[0-9a-z]+/i, r["text"]) |> hd()

  defp open_access_cards(h),
    do: Db.where(ToolHost.projection(h), "asks", &(&1["status"] in [nil, "open"] and is_map(&1["access"])))

  test "the same request twice leaves one open card; after it is answered a new request gets a new card", %{h: h} do
    assert call(h, 1, "hub_spawn", %{"task" => "x", "name" => "kid", "preset" => "build"}, @root)["ok"]
    assert_receive {:pushed, %{"cmd" => %{"op" => "spawn"}}}
    kid = sid(1)

    args = %{"add" => %{"pace" => "together"}, "why" => "focus"}
    first = call(h, 2, "hub_access_request", args, kid)
    assert first["ok"], inspect(first)
    again = call(h, 3, "hub_access_request", args, kid)
    assert again["ok"], inspect(again)

    assert [card] = open_access_cards(h)
    assert card["id"] == ask_id(first)
    assert call(h, 4, "hub_approve", %{"ask" => card["id"], "option" => "deny"}, @root)["ok"]
    assert open_access_cards(h) == []
  end
end
