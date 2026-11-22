defmodule Polianka.Pi.SyncTest do
  use ExUnit.Case, async: false
  alias Polianka.Pi.{Import, Sync}

  setup do
    root = Path.join(System.tmp_dir!(), "pisync-#{System.unique_integer([:positive])}")
    sess = Path.join(root, "pisessions")
    old = System.get_env("PI_CODING_AGENT_SESSION_DIR")
    old_agent = System.get_env("PI_CODING_AGENT_DIR")
    System.put_env("PI_CODING_AGENT_SESSION_DIR", sess)
    System.put_env("PI_CODING_AGENT_DIR", Path.join(root, "agent"))

    on_exit(fn ->
      if old, do: System.put_env("PI_CODING_AGENT_SESSION_DIR", old), else: System.delete_env("PI_CODING_AGENT_SESSION_DIR")
      if old_agent, do: System.put_env("PI_CODING_AGENT_DIR", old_agent), else: System.delete_env("PI_CODING_AGENT_DIR")
      File.rm_rf(root)
    end)

    cwd = Path.join(root, "proj")
    File.mkdir_p!(cwd)
    %{root: root, sess: sess, cwd: cwd, home: Path.join(root, "jhome")}
  end

  defp write_pi(file, entries), do: File.write!(file, Enum.map_join(entries, "", &(JSON.encode!(&1) <> "\n")))

  defp pi_file(sess, cwd) do
    File.mkdir_p!(sess)
    f = Path.join(sess, "a.jsonl")

    write_pi(f, [
      %{"type" => "session", "id" => "s", "cwd" => cwd},
      %{"type" => "model_change", "id" => "e1", "parentId" => nil, "provider" => "anthropic", "modelId" => "claude-x"},
      %{"type" => "custom", "id" => "e2", "parentId" => "e1", "customType" => "polianka.topic", "data" => %{"topic_id" => "t1", "name" => "demo"}},
      %{"type" => "custom", "id" => "e3", "parentId" => "e2", "customType" => "polianka.root_session_id", "data" => %{"session_id" => "root1"}},
      %{"type" => "message", "id" => "e4", "parentId" => "e3", "message" => %{"role" => "user", "content" => "hi", "timestamp" => 1_700_000_000_000}},
      %{"type" => "message", "id" => "e5", "parentId" => "e4",
        "message" => %{"role" => "assistant", "content" => [%{"type" => "thinking", "thinking" => "hmm"}, %{"type" => "toolCall", "id" => "c:1", "name" => "bash", "arguments" => %{"cmd" => "ls"}}],
          "usage" => %{"cost" => %{"total" => 0.5}}}},
      %{"type" => "message", "id" => "e6", "parentId" => "e5", "message" => %{"role" => "toolResult", "toolCallId" => "c:1", "toolName" => "bash", "content" => [%{"type" => "text", "text" => "a.txt"}]}},
      %{"type" => "message", "id" => "e7", "parentId" => "e6", "message" => %{"role" => "assistant", "content" => [%{"type" => "toolCall", "id" => "c2", "name" => "read", "arguments" => %{}}]}}
    ])

    f
  end

  test "G60: find pi topic by name and seed a jcode session", %{sess: sess, cwd: cwd, home: home} do
    f = pi_file(sess, cwd)
    assert %{file: ^f, entry: %{"topic_id" => "t1", "root_session_id" => "root1"}} = Import.find_topic(cwd, "demo")
    assert Import.find_topic(cwd, "other") == nil
    assert Import.find_topic(Path.join(cwd, "elsewhere"), "demo") == nil

    sid = Import.new_session_id()
    assert String.starts_with?(sid, "session_pi_")
    n = Import.seed_session(home, sid, Import.find_topic(cwd, "demo"), cwd, "demo")
    s = Import.read_json(Path.join([home, "sessions", sid <> ".json"]))
    assert length(s["messages"]) == n and s["title"] == "demo" and s["working_dir"] == cwd
    [u, a, r, a2, missing] = s["messages"]
    assert u["content"] == [%{"type" => "text", "text" => "hi"}] and is_binary(u["timestamp"])
    assert [%{"type" => "reasoning_trace"}, %{"type" => "tool_use", "id" => "c_1", "name" => "bash"}] = a["content"]
    assert [%{"type" => "tool_result", "tool_use_id" => "c_1", "content" => "a.txt"}] = r["content"]
    assert [%{"type" => "tool_use", "id" => "c2"}] = a2["content"]
    assert [%{"type" => "tool_result", "tool_use_id" => "c2", "is_error" => true}] = missing["content"]
  end

  test "G60: orphan tool result becomes text, compaction becomes summary" do
    msgs = Import.to_jcode_messages([%{"role" => "toolResult", "toolCallId" => "x", "toolName" => "bash", "content" => "out"}])
    assert [%{"role" => "user", "content" => [%{"type" => "text", "text" => "[tool result bash]\nout"}]}] = msgs
  end

  test "G59: jcode → pi export creates a pi file pi's picker finds, then pi → jcode delta imports", %{cwd: cwd, home: home} do
    sid = "session_j_1"
    identity = Path.join(home, "topic.json")
    File.mkdir_p!(Path.join(home, "sessions"))

    File.write!(Path.join([home, "sessions", sid <> ".json"]), JSON.encode!(%{
      "id" => sid, "model" => "claude-opus[1m]", "provider_key" => "claude", "reasoning_effort" => "high",
      "messages" => [%{"id" => "m1", "role" => "user", "content" => [%{"type" => "text", "text" => "go [context-ref: m00012]"}]}]}))

    File.write!(Path.join([home, "sessions", sid <> ".journal.jsonl"]),
      JSON.encode!(%{"append_messages" => [%{"id" => "m2", "role" => "assistant", "content" => [%{"type" => "text", "text" => "done"}, %{"type" => "tool_use", "id" => "t9", "name" => "bash", "input" => %{}}]}]}) <> "\n{bad")

    File.write!(Path.join(home, "polianka-cost.json"), JSON.encode!(%{"total" => 1.25}))
    entry = %{"topic_id" => "t2", "name" => "jt", "root_session_id" => "rootJ"}
    opts = %{cwd: cwd, name: "jt", entry: entry, home: home, sid: sid, identity: identity}

    assert Sync.export_jcode_to_pi(opts) == 3
    sync = Import.read_json(identity)["sync"]
    assert sync["jcode_msgs"] == 2 and sync["cost"] == 1.25
    pf = sync["pi_file"]
    assert %{file: ^pf, entry: %{"root_session_id" => "rootJ"}} = Import.find_topic(cwd, "jt")
    assert Sync.pi_model_pref(pf) == %{"provider" => "anthropic", "id" => "claude-opus", "thinking" => "high"}
    assert_in_delta Sync.pi_total_cost(pf), 1.25, 1.0e-9
    es = Import.read_entries(pf)
    assert Enum.any?(es, &(&1["message"]["content"] == [%{"type" => "text", "text" => "go"}]))
    assert Enum.any?(es, &(&1["message"]["role"] == "toolResult" and &1["message"]["isError"]))

    # nothing new: no-op
    assert Sync.export_jcode_to_pi(opts) == 0

    # pi continues: a model switch, a message with cost
    leaf = Sync.pi_leaf(pf)
    File.write!(pf, Enum.map_join([
      %{"type" => "model_change", "id" => "p1", "parentId" => leaf, "provider" => "openai", "modelId" => "gpt-9"},
      %{"type" => "message", "id" => "p2", "parentId" => "p1", "message" => %{"role" => "user", "content" => "from pi"}},
      %{"type" => "message", "id" => "p3", "parentId" => "p2", "message" => %{"role" => "assistant", "content" => [%{"type" => "text", "text" => "ok"}], "usage" => %{"cost" => %{"total" => 0.75}}}}
    ], "", &(JSON.encode!(&1) <> "\n")), [:append])

    assert Sync.import_pi_delta(%{home: home, sid: sid, identity: identity}) == 2
    s = Sync.read_jcode_session(home, sid)
    assert length(s.messages) == 4 and s.meta["model"] == "claude-opus[1m]"
    refute File.exists?(Path.join([home, "sessions", sid <> ".journal.jsonl"]))
    ident = Import.read_json(identity)
    assert ident["pending_model"] == %{"provider" => "openai", "id" => "gpt-9"}
    assert ident["sync"]["pi_leaf"] == "p3" and ident["sync"]["jcode_msgs"] == 4
    cost = Import.read_json(Path.join(home, "polianka-cost.json"))
    assert_in_delta cost["total"], 2.0, 1.0e-9
    assert_in_delta cost["byModel"]["pi/earlier"], 0.75, 1.0e-9

    # idempotent
    assert Sync.import_pi_delta(%{home: home, sid: sid, identity: identity}) == 0

    # a pi branch that left the synced tip is not copied
    File.write!(pf, JSON.encode!(%{"type" => "message", "id" => "q1", "parentId" => "zz", "message" => %{"role" => "user", "content" => "fork"}}) <> "\n", [:append])
    assert Sync.import_pi_delta(%{home: home, sid: sid, identity: identity}) == 0
    assert Import.read_json(identity)["sync"]["pi_leaf"] == "q1"
  end

  test "G59: pi_model_of_jcode and strip_refs" do
    assert Sync.pi_model_of_jcode(%{"model" => "gpt-5", "provider_key" => "x"}) == %{"provider" => "openai", "id" => "gpt-5"}
    assert Sync.pi_model_of_jcode(%{"model" => "kimi", "provider_key" => "openrouter"}) == nil
    assert Sync.strip_refs("a [context-ref: m1] b\n[context-ref: m00002]") == "a b"
  end
end
