defmodule Polianka.Test.D1Monitors do
  @moduledoc """
  Gate 5 for lane D1: the monitors of the message properties must read zero on a test store.

  Uses lane I's `Polianka.Records.Monitors` when it is built in; until then the same checks inline, over the same
  record fields (`model_got`, `effect_key`), so the numbers match once lane I lands.
  """

  alias Polianka.Records.Store

  @props ~w(AtMostOnceToModel StatusTruthful NotSentMeansNotSent OnceEach)

  @doc "Violations of the D1 record properties in `store` (an empty list is zero)."
  def violations(store) do
    # looked up at run time: lane I may not be merged yet
    mon = monitors()

    if mon && function_exported?(mon, :check, 3) do
      recs = Store.list(store, [])
      Enum.flat_map(@props, &mon.check(&1, recs, %{store: :test}))
    else
      store |> Store.list(kind: "message", half: "request") |> inline()
    end
  end

  defp monitors do
    mon = Module.safe_concat(["Polianka.Records.Monitors"])
    if Code.ensure_loaded?(mon), do: mon
  rescue
    ArgumentError -> nil
  end

  defp inline(msgs) do
    got = &(&1.data["model_got"] || 0)

    twice = for r <- msgs, got.(r) > 1, do: {"AtMostOnceToModel", r.id}
    false_done = for r <- msgs, r.state == "done", got.(r) == 0, do: {"StatusTruthful", r.id}
    false_fail = for r <- msgs, r.state == "failed", got.(r) > 0, do: {"NotSentMeansNotSent", r.id}

    twice ++ false_done ++ false_fail ++ dups(msgs)
  end

  defp dups(msgs) do
    msgs
    |> Enum.filter(&(&1.state != "cancelled" and is_binary(&1.data["effect_key"])))
    |> Enum.group_by(& &1.data["effect_key"])
    |> Enum.flat_map(fn
      {_, [_, _ | _] = rs} -> Enum.map(rs, &{"OnceEach", &1.id})
      _ -> []
    end)
  end
end
