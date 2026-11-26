defmodule Polianka.Tools.GenDefsTest do
  use ExUnit.Case, async: true

  @gen Path.expand("../../lib/polianka/tools/gen_defs.mjs", __DIR__)
  @defs Path.expand("../../lib/polianka/tools/defs.json", __DIR__)

  @tools_ts """
  export const POLIANKA_TOOL_NAMES = ["hub_action", "hub_action_cancel", "hub_git"];
  export const ROLE_TOOLS = {manager: ["hub_action", "hub_git"], reviewer: ["hub_git"]};
  export const toolDefs = (T) => [
    {name: "hub_action", parameters: T.Object({a: T.String()})},
    {name: "hub_action_cancel", parameters: T.Object({})},
    {name: "hub_git", parameters: T.Object({b: T.Optional(T.Number())})},
  ];
  """

  @tag :node
  test "regenerating from a TS table without hub_run_approved keeps the Elixir-only tool" do
    node = System.find_executable("node") || flunk("node not on PATH")
    dir = Path.join(System.tmp_dir!(), "gendefs-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    File.write!(Path.join(dir, "tools.ts"), @tools_ts)

    {out, 0} = System.cmd(node, [@gen, dir])
    j = JSON.decode!(out)
    # elixir_only.json tools whose anchor is missing from this tiny table go last
    assert j["names"] == [
             "hub_action",
             "hub_action_cancel",
             "hub_run_approved",
             "hub_git",
             "hub_propose_roots",
             "hub_request_topic_access",
             "hub_view_cookie",
             "hub_access"
           ]

    assert j["roles"]["manager"] == [
             "hub_action",
             "hub_run_approved",
             "hub_git",
             "hub_propose_roots",
             "hub_request_topic_access",
             "hub_view_cookie",
             "hub_access"
           ]

    assert j["roles"]["reviewer"] == ["hub_git", "hub_view_cookie", "hub_access"]

    assert Enum.map(j["defs"], & &1["name"]) == [
             "hub_action",
             "hub_action_cancel",
             "hub_run_approved",
             "hub_git",
             "hub_propose_roots",
             "hub_request_topic_access",
             "hub_view_cookie",
             "hub_access"
           ]

    assert Enum.find(j["defs"], &(&1["name"] == "hub_git"))["parameters"]["required"] == []
  end

  test "the checked-in defs.json carries every Elixir-only tool def and role entry" do
    defs = JSON.decode!(File.read!(@defs))
    extra = JSON.decode!(File.read!(Path.join(Path.dirname(@gen), "elixir_only.json")))["tools"]

    for t <- extra do
      n = t["def"]["name"]
      assert t["def"] == Enum.find(defs["defs"], &(&1["name"] == n))
      assert n in defs["names"]
      for {r, _} <- t["roles"], do: assert(n in defs["roles"][r], "#{n} missing from role #{r}")
    end
  end
end
