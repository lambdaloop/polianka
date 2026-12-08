defmodule Polianka.Root.ComposeGoldenTest do
  use ExUnit.Case, async: true
  alias Polianka.Root.{PromptCompose, PromptsRt}

  @fx Path.join(__DIR__, "fixtures")

  defp j(v), do: v |> JSON.encode!() |> JSON.decode!()

  test "composeFor matches the golden fixtures for every case and session" do
    inp = File.read!(Path.join(@fx, "input_compose.json")) |> JSON.decode!()
    exp = File.read!(Path.join(@fx, "expected_compose.json")) |> JSON.decode!()
    cases = Map.new(inp["compose_cases"], &{&1["name"], &1["state"]})

    for e <- exp do
      # fixtures were generated with TZ=UTC
      st = cases[e["case"]] |> Map.put("utc_offset_min", 0)

      lib =
        PromptCompose.load_library(
          shipped_dir: Path.join(@fx, "prompts"),
          repo: if(st["folder"], do: Path.join(@fx, "folder_repo"))
        )

      sid = e["sid"]
      tag = "#{e["case"]}/#{sid}"

      try do
        c = PromptsRt.compose_for(st, lib, sid)
        card = PromptsRt.card_for(st, sid)
        refute Map.has_key?(e, "error"), "#{tag}: expected error #{e["error"]}"
        # R13 replaced the TS presence/autonomy section with one fixed ask-timeout line
        assert Map.delete(j(Map.new(c.sections)), "polianka_presence") == Map.delete(e["sections"], "polianka_presence"),
               tag

        if Map.has_key?(e["sections"], "polianka_presence"),
          do: assert(c.sections |> Map.new() |> Map.get("polianka_presence") =~ "waits until its deadline"),
          else: :ok

        assert Map.delete(j(c.record), "composed_at") == e["record"], tag
        assert j(c.warnings) == e["warnings"], tag
        assert {card.hash, card.ids, card.omitted} == {e["card_hash"], e["card_ids"], e["card_omitted"]}, tag
      rescue
        err in Polianka.Root.PromptError -> assert err.code == e["error"], tag
      end
    end
  end

  test "a root view without its model still reads as a sentence" do
    inp = File.read!(Path.join(@fx, "input_compose.json")) |> JSON.decode!()
    exp = File.read!(Path.join(@fx, "expected_compose.json")) |> JSON.decode!()
    cases = Map.new(inp["compose_cases"], &{&1["name"], &1["state"]})
    e = Enum.find(exp, &(is_map(&1["sections"]) and &1["sections"]["polianka_base"] =~ "You are the manager"))
    st = cases[e["case"]] |> Map.put("utc_offset_min", 0) |> Map.drop(["root_model", "root_thinking"])

    lib =
      PromptCompose.load_library(
        shipped_dir: Path.join(@fx, "prompts"),
        repo: if(st["folder"], do: Path.join(@fx, "folder_repo"))
      )

    base = PromptsRt.compose_for(st, lib, e["sid"]).sections |> Map.new() |> Map.get("polianka_base")
    assert base =~ "You are the manager of topic **"
    refute base =~ "on  ·"
    refute base =~ ", on ."
  end

  test "presence times are local: an explicit offset shifts HH:MM, nil uses the host zone" do
    ms = 1_795_176_000_000
    assert PromptsRt.local_hhmm(ms, 0) == "12:00"
    assert PromptsRt.local_hhmm(ms, 90) == "13:30"
    {{_, _, _}, {h, m, _}} = :calendar.universal_time_to_local_time({{2026, 11, 20}, {12, 0, 0}})
    assert PromptsRt.local_hhmm(ms) == :io_lib.format("~2..0B:~2..0B", [h, m]) |> IO.iodata_to_binary()
  end
end
