defmodule Polianka.Tools.BudgetPrepTest do
  # A stalled attachment read (a slow disk) runs under the call's reply budget: the caller gets
  # "still running" at the budget, not after the read finishes.
  use ExUnit.Case, async: false

  alias Polianka.Tools
  alias Polianka.Tools.Ctx

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    file = Path.join(dir, "a.txt")
    File.write!(file, "x")
    Application.put_env(:polianka, :test_tool_prep_delay_ms, 1_500)
    on_exit(fn -> Application.delete_env(:polianka, :test_tool_prep_delay_ms) end)

    ctx = Ctx.build("s_budget_prep", "t_budget_prep", dir, "build", budget_ms: 300, emit: fn _, _, _, _ -> :ok end)
    %{ctx: ctx, att: file}
  end

  test "a stalled attachment read answers at the reply budget, not after the read", %{ctx: ctx, att: att} do
    t0 = System.monotonic_time(:millisecond)

    res =
      Tools.call(ctx, "hub_post", %{
        "text" => "budget check",
        "takeaway" => "budget check",
        "attachments" => [%{"path" => att}]
      })

    elapsed = System.monotonic_time(:millisecond) - t0

    assert {:ok, %{"details" => %{"pending" => "h_" <> _}}} = res
    assert elapsed < 1_000, "call waited #{elapsed} ms for the attachment read"
  end
end
