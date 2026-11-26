defmodule Polianka.Root.EdgePromptsComposeTest do
  use ExUnit.Case, async: true
  alias Polianka.Edge.Runtime.Prompts

  @dir Path.join(__DIR__, "fixtures")
  @cases @dir |> Path.join("input_compose.json") |> File.read!() |> JSON.decode!() |> Map.fetch!("compose_cases")

  test "compose/3 joins the composed sections for root and children" do
    st = hd(@cases)["state"] |> Map.put("folder", false)
    opts = [prompts_dir: Path.join(@dir, "prompts"), read_task: fn _ -> nil end]

    assert {:ok, text, c} = Prompts.compose(st, st["root_sid"], opts)
    assert text =~ "## Ledger card"
    # each section under its tag, as the prompt text refers to <polianka_task> etc.
    assert text =~ ~r/<polianka_ledger_card>\n.*## Ledger card.*<\/polianka_ledger_card>/s
    assert String.starts_with?(text, "<polianka_base>\n")
    assert c.record.role == "manager"

    for ch <- st["children"] do
      assert {:ok, t, _} = Prompts.compose(st, ch["id"], opts)
      assert is_binary(t) and t != ""

      if ch["scratch_dir"] do
        assert {:ok, t2, _} =
                 Prompts.compose(st, ch["id"], Keyword.put(opts, :read_task, fn _ -> "# Task card — x" end))

        assert t2 =~ "<polianka_task>\n# Task card — x\n</polianka_task>"
      end
    end
  end

  test "for_role/2 is unchanged" do
    assert Prompts.for_role(nil) =~ "Role: worker"
  end
end
