defmodule Polianka.Records.VerifyModelBTest do
  @moduledoc """
  Gaps between the code and the Quint model `quint/recs.qnt` found by the part B check
  (`dev/sessions/records-build/build/verify-model-b.md`). Each test asserts the model's behaviour and fails today.
  Run: mix test test/records/verify_model_b_test.exs --include known_gap
  """
  use ExUnit.Case, async: false
  @moduletag :capture_log
  @moduletag :known_gap

  import Polianka.Records.ReconcilerKit, only: [start_store: 1, start_runner: 2, await_request_state: 5]

  alias Polianka.Records.Requests.Prune
  alias Polianka.Records.Store
  alias Polianka.Watches.Core

  @lib Path.expand("../../lib", __DIR__)

  defp lib_files, do: Path.wildcard(Path.join(@lib, "**/*.ex"))

  # WAKE_RECORD / mgrRead (recs.qnt L121-123, L334-337): every wake record other than a card wake is read by the
  # manager by cursor (WakeFeed) and is done once taken. Nothing in lib reads the feed, so watch-end and land
  # wakes are written but never reach the session and stay open forever.
  test "WAKE_RECORD: a process in lib reads the manager wake feed" do
    readers =
      for f <- lib_files(),
          not String.ends_with?(f, "records/d2/wake_feed.ex"),
          File.read!(f) =~ ~r/WakeFeed\.read\(/,
          do: Path.relative_to(f, @lib)

    assert readers != [], "no caller of Polianka.Records.D2.WakeFeed.read/2 in lib"
  end

  # recs.qnt pruneEnd/pruneCancel (L400-406): the end of a prune wakes the manager (wake id 23), like land does
  # (records/requests/land.ex:149-157). records/requests/prune.ex advances done/failed with no wake record.
  test "prune: a finished prune request writes a wake for the manager" do
    store = start_store(:event_store)

    start_runner(store, reconciler: Prune, kinds: ["prune"], state: %{store: store}, owner: "node:t1")

    gone = Path.join(System.tmp_dir!(), "vmb_gone_#{System.unique_integer([:positive])}")

    {:ok, _} = Prune.submit(store, "session:s1", "t1", "p1", %{"path" => gone, "session" => "s1", "manager" => "s1"})

    assert %{state: "done"} = await_request_state(store, "prune", "t1:p1", "done", 5_000)
    assert Store.list(store, kinds: ["wake"], half: "request") != [], "no wake for the finished prune"
  end

  # WATCH_RULES (recs.qnt watch L374-383): a watch that ended for any reason wakes its owner. The default wake_on
  # (watches/core.ex:326) omits "broken" (step.ex:190) and "unmatched" (step.ex:225), so those ends are silent.
  test "WATCH_RULES: the default wake_on wakes on broken and unmatched ends" do
    s = Core.normalize(%{name: "job", check: "squeue", done_when: %{regex: "DONE"}, wake: "check results", every: 60})
    assert "broken" in s["wake_on"]
    assert "unmatched" in s["wake_on"]
  end

  # c12: prompt lines ship only with the code that makes them true. records/wake_digest/new.md promises a wake
  # digest ("Since your last turn / Open / Waiting on you"); no lib code builds it.
  test "c12: the wake digest the prompt promises is built in lib" do
    builders = for f <- lib_files(), File.read!(f) =~ "Since your last turn", do: Path.relative_to(f, @lib)
    builders = Enum.reject(builders, &(&1 =~ "prompt_eval"))
    assert builders != [], "no lib code builds the wake digest"
  end
end
