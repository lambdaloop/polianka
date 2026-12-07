defmodule Polianka.Records.ShadowTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Polianka.Records.Shadow

  # Counters are global per {kind, topic}: each test uses its own topic.
  setup ctx, do: %{topic: "shadow-#{ctx.line}"}

  test "equal results count as same after normalization", %{topic: t} do
    old = %{state: :running, at: {1, 2}, items: [%{id: "a"}]}
    new = %{"state" => "running", "at" => [1, 2], "items" => [%{"id" => "a"}]}
    assert Shadow.compare("watch", t, old, new) == :same
    assert %{same: 1, differ: 0, explained: 0, last_diffs: []} = Shadow.report("watch", t)
  end

  test "diffs name the path, are logged and kept newest first, bounded", %{topic: t} do
    log =
      capture_log(fn ->
        assert {:differ, [%{path: ["items", 0, "id"], old: "a", new: "b"}]} =
                 Shadow.compare("watch", t, %{items: [%{id: "a"}]}, %{items: [%{id: "b"}]})
      end)

    assert log =~ "records shadow diff watch #{t}"

    capture_log(fn -> for i <- 1..12, do: Shadow.compare("watch", t, %{n: 0}, %{n: i}) end)
    r = Shadow.report("watch", t)
    assert r.differ == 13 and r.same == 0
    assert length(r.last_diffs) == 10
    assert [%{diffs: [%{path: ["n"], new: 12}]} | _] = r.last_diffs
  end

  test "missing keys and ignored keys", %{topic: t} do
    capture_log(fn ->
      assert {:differ, [%{path: ["b"], old: :missing, new: 1}]} = Shadow.compare("watch", t, %{a: 1}, %{a: 1, b: 1})
    end)

    assert :same =
             Shadow.compare("watch", t, %{a: 1, at_ms: 5, x: %{at_ms: 1}}, %{a: 1, at_ms: 9, x: %{}}, ignore: [:at_ms])
  end

  test "lane normalize and explain hooks", %{topic: t} do
    sort = fn m -> Map.update(m, "ids", [], &Enum.sort/1) end
    assert :same = Shadow.compare("watch", t, %{ids: ["b", "a"]}, %{ids: ["a", "b"]}, normalize: sort)

    explain = fn diffs -> if Enum.all?(diffs, &(&1.path == ["latency"])), do: "timing", else: nil end
    assert {:explained, "timing", _} = Shadow.compare("watch", t, %{latency: 1}, %{latency: 2}, explain: explain)
    assert %{same: 1, explained: 1, differ: 0} = Shadow.report("watch", t)
  end

  test "run returns the old result even when the records side crashes", %{topic: t} do
    assert Shadow.run("watch", t, :old_answer, fn -> :old_answer end) == :old_answer

    log = capture_log(fn -> assert Shadow.run("watch", t, :old_answer, fn -> raise "boom" end) == :old_answer end)
    assert log =~ "crashed"

    capture_log(fn -> assert Shadow.run("watch", t, 1, fn -> throw(:x) end) == 1 end)
    assert %{same: 1, differ: 2} = Shadow.report("watch", t)
  end

  test "a topic is clean only after a diff-free window", %{topic: t} do
    refute Shadow.clean_for?("watch", t, 1000, 0)
    :same = Shadow.compare("watch", t, 1, 1, now_ms: 0)
    refute Shadow.clean_for?("watch", t, 1000, 999)
    assert Shadow.clean_for?("watch", t, 1000, 1000)

    capture_log(fn -> Shadow.compare("watch", t, 1, 2, now_ms: 5000) end)
    refute Shadow.clean_for?("watch", t, 1000, 5500)
    assert Shadow.clean_for?("watch", t, 1000, 6000)

    :ok = Shadow.reset("watch", t)
    assert %{same: 0, differ: 0, last_diffs: []} = Shadow.report("watch", t)
  end

  test "kinds and topics are counted apart", %{topic: t} do
    :same = Shadow.compare("watch", t, 1, 1)
    :same = Shadow.compare("message", t, 1, 1)
    :same = Shadow.compare("watch", t <> "-other", 1, 1)
    assert %{same: 1} = Shadow.report("watch", t)
  end
end
