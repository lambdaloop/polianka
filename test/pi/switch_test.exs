defmodule Polianka.Pi.SwitchTest do
  use ExUnit.Case, async: false
  alias Mix.Tasks.Polianka.ImportPi
  alias Polianka.Pi.{Import, Switch}

  setup do
    root = Path.join(System.tmp_dir!(), "pisync-#{System.unique_integer([:positive])}")
    sess = Path.join(root, "pisessions")
    old = System.get_env("PI_CODING_AGENT_SESSION_DIR")
    old_agent = System.get_env("PI_CODING_AGENT_DIR")
    System.put_env("PI_CODING_AGENT_SESSION_DIR", sess)
    System.put_env("PI_CODING_AGENT_DIR", Path.join(root, "agent"))

    on_exit(fn ->
      if old,
        do: System.put_env("PI_CODING_AGENT_SESSION_DIR", old),
        else: System.delete_env("PI_CODING_AGENT_SESSION_DIR")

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
      %{
        "type" => "custom",
        "id" => "e2",
        "parentId" => "e1",
        "customType" => "polianka.topic",
        "data" => %{"topic_id" => "t1", "name" => "demo"}
      },
      %{
        "type" => "custom",
        "id" => "e3",
        "parentId" => "e2",
        "customType" => "polianka.root_session_id",
        "data" => %{"session_id" => "root1"}
      },
      %{
        "type" => "message",
        "id" => "e4",
        "parentId" => "e3",
        "message" => %{"role" => "user", "content" => "hi", "timestamp" => 1_700_000_000_000}
      },
      %{
        "type" => "message",
        "id" => "e5",
        "parentId" => "e4",
        "message" => %{
          "role" => "assistant",
          "content" => [
            %{"type" => "thinking", "thinking" => "hmm"},
            %{"type" => "toolCall", "id" => "c:1", "name" => "bash", "arguments" => %{"cmd" => "ls"}}
          ],
          "usage" => %{"cost" => %{"total" => 0.5}}
        }
      },
      %{
        "type" => "message",
        "id" => "e6",
        "parentId" => "e5",
        "message" => %{
          "role" => "toolResult",
          "toolCallId" => "c:1",
          "toolName" => "bash",
          "content" => [%{"type" => "text", "text" => "a.txt"}]
        }
      },
      %{
        "type" => "message",
        "id" => "e7",
        "parentId" => "e6",
        "message" => %{
          "role" => "assistant",
          "content" => [%{"type" => "toolCall", "id" => "c2", "name" => "read", "arguments" => %{}}]
        }
      }
    ])

    f
  end

  test "G60: pi-started topic is adopted, pending_model taken, then the delta path on the next start", %{
    sess: sess,
    cwd: cwd,
    home: home
  } do
    f = pi_file(sess, cwd)
    assert {:ok, %{seeded: 5}} = Switch.prepare_jcode_root(home, cwd, "demo")
    ident = Import.read_json(Switch.identity(home))
    assert ident["entry"]["topic_id"] == "t1" and ident["imported_from"]["file"] == f
    assert ident["pending_model"] != nil
    assert Switch.take_pending_model(home) != nil
    refute Map.has_key?(Import.read_json(Switch.identity(home)), "pending_model")
    assert Import.read_json(Path.join(home, "polianka-cost.json"))["total"] == 0.5
    # second start: delta import path, nothing new
    assert {:ok, %{seeded: nil, imported: 0}} = Switch.prepare_jcode_root(home, cwd, "demo")
  end

  test "mix polianka.import_pi imports a pi topic into the given home, and again is a no-op", %{
    sess: sess,
    cwd: cwd,
    home: home
  } do
    pi_file(sess, cwd)
    out = ExUnit.CaptureIO.capture_io(fn -> ImportPi.run(["--folder", cwd, "--topic", "demo", "--home", home]) end)
    assert out =~ "seeded 5"
    assert Import.read_json(Switch.identity(home))["entry"]["topic_id"] == "t1"
    out2 = ExUnit.CaptureIO.capture_io(fn -> ImportPi.run(["--folder", cwd, "--topic", "demo", "--home", home]) end)
    assert out2 =~ "nothing to import"
    assert_raise Mix.Error, fn -> ImportPi.run(["--folder", cwd]) end
  end

  test "no pi topic: nothing happens", %{cwd: cwd, home: home} do
    assert {:ok, %{seeded: nil, imported: 0}} = Switch.prepare_jcode_root(home, cwd, "nope")
    refute File.exists?(Switch.identity(home))
  end
end
