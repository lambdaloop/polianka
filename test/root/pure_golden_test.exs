defmodule Polianka.Root.PureGoldenTest do
  @moduledoc "Golden: pure root helpers vs the TS reference (fixtures/expected_pure.json, regenerate with fixtures/gen.ts)."
  use ExUnit.Case, async: true
  alias Polianka.Root.{MgrQueue, Settle, Outstanding, Stale, Obligations}

  @dir Path.join(__DIR__, "fixtures")
  @inp @dir |> Path.join("input_pure.json") |> File.read!() |> JSON.decode!()
  @exp @dir |> Path.join("expected_pure.json") |> File.read!() |> JSON.decode!()

  # atom-keyed result maps -> JSON shape
  defp j(v), do: v |> JSON.encode!() |> JSON.decode!()

  test "digest_text" do
    assert Enum.map(@inp["digest"], &MgrQueue.digest_text/1) == @exp["digest"]
  end

  test "says_waiting / waiting_why" do
    assert Enum.map(@inp["says_waiting"], &Settle.says_waiting/1) == @exp["says_waiting"]
    assert Enum.map(@inp["waiting_why"], &Settle.waiting_why/1) == @exp["waiting_why"]
  end

  test "outstanding_work" do
    got =
      Enum.map(
        @inp["outstanding"],
        &(Outstanding.outstanding_work(&1) |> Map.put(:in_process, Outstanding.in_process_work(&1)) |> j())
      )

    assert got == @exp["outstanding"]
  end

  test "idle_gate, relaunch_outcome, release_id_of, age_text" do
    assert Enum.map(@inp["idle_gate"], &j(Stale.idle_gate(&1))) == @exp["idle_gate"]

    assert Enum.map(@inp["relaunch_outcome"], fn [p, m] -> j(Stale.relaunch_outcome(p, m)) end) ==
             @exp["relaunch_outcome"]

    assert Enum.map(@inp["release_id"], &Stale.release_id_of/1) == @exp["release_id"]
    assert Enum.map(@inp["age_text"], &Obligations.age_text/1) == @exp["age_text"]
  end

  test "release watch" do
    got =
      Enum.map(@inp["release_watch"], fn sc ->
        w0 = Stale.new_watch(sc["mine"], settle_ms: sc["settle_ms"], attempts: sc["attempts"] || %{})

        {trace, _} =
          Enum.map_reduce(sc["ticks"], w0, fn t, w ->
            g = t["gate"] || %{"idle" => true, "why" => nil}

            {d, w} =
              Stale.tick(w, %{
                now: t["now"],
                live: t["live"],
                auto: sc["auto"] != false,
                gate: %{idle: g["idle"], why: g["why"]}
              })

            {j(%{
               d: d,
               stale: Stale.stale?(w, t["now"]),
               stale_for: Stale.stale_for_ms(w, t["now"]),
               attempts: w.attempts
             }), w}
          end)

        trace
      end)

    assert got == @exp["release_watch"]
  end
end
