defmodule Polianka.Session.InflightCapTest do
  use ExUnit.Case, async: true

  alias Polianka.Session.Server.Msg

  test "B197: two sends of the same text with their own ids both stay, a repeat of one id and a bare repeat collapse" do
    a = %{"text" => "yes", "cmd_id" => "c1"}
    b = %{"text" => "yes", "cmd_id" => "c2"}

    assert Msg.cap_inflight([a, b]) == [a, b]
    assert Msg.cap_inflight([a, a, b]) == [a, b]
    assert Msg.cap_inflight(["go", "go"]) == ["go"]
  end

  test "the cap keeps the newest inputs and the newest hub notices" do
    msgs = for n <- 1..80, do: %{"text" => "m#{n}", "cmd_id" => "c#{n}"}
    kept = Msg.cap_inflight(msgs)
    assert length(kept) == 50
    assert List.last(kept)["text"] == "m80"

    notices = for n <- 1..6, do: %{"text" => "[polianka] digest #{n}", "cmd_id" => "n#{n}"}

    assert Msg.cap_inflight(notices) |> Enum.map(& &1["text"]) == [
             "[polianka] digest 4",
             "[polianka] digest 5",
             "[polianka] digest 6"
           ]
  end

  test "the input the cap pushes past 50 is overflow to show as expired, a repeat and a superseded digest are not" do
    msgs = for n <- 1..51, do: %{"text" => "m#{n}", "cmd_id" => "c#{n}"}
    kept = Msg.cap_inflight(msgs)
    assert length(kept) == 50
    assert Msg.inflight_overflow(msgs, kept) == [%{"text" => "m1", "cmd_id" => "c1"}]

    twice = [%{"text" => "yes", "cmd_id" => "c1"}, %{"text" => "yes", "cmd_id" => "c1"}]
    assert Msg.inflight_overflow(twice, Msg.cap_inflight(twice)) == []

    digests = for n <- 1..5, do: %{"text" => "[polianka] digest #{n}", "cmd_id" => "n#{n}"}
    assert Msg.inflight_overflow(digests, Msg.cap_inflight(digests)) == []
  end
end
