defmodule Polianka.TopicNode.LockWiringTest do
  use ExUnit.Case, async: false

  alias Polianka.{BuildSlots, Flags}
  alias Polianka.Jcode.LaunchGate
  alias Polianka.TopicNode.{Flock, Slots}

  setup do
    root = Path.join(System.tmp_dir!(), "pe_wiring_#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    old_dir = System.get_env("POLIANKA_SLOT_DIR")
    old_cfg = Application.get_env(:polianka, :topic_node)
    old_slots = Application.get_env(:polianka, :test_launch_slots)
    System.put_env("POLIANKA_SLOT_DIR", Path.join(root, "run"))
    Application.put_env(:polianka, :topic_node, id: "wiring_t")
    Flags.put_local(:topic_node_locks, "wiring_t", true)

    on_exit(fn ->
      restore_env("POLIANKA_SLOT_DIR", old_dir)
      restore(:topic_node, old_cfg)
      restore(:test_launch_slots, old_slots)
      :persistent_term.erase({Flags, :topic_node_locks})
      File.rm_rf(root)
    end)

    {:ok, root: root}
  end

  defp restore_env(key, nil), do: System.delete_env(key)
  defp restore_env(key, v), do: System.put_env(key, v)

  defp restore(key, nil), do: Application.delete_env(:polianka, key)
  defp restore(key, v), do: Application.put_env(:polianka, key, v)

  test "launch gate refuses a launch when every cross-node slot is held" do
    Application.put_env(:polianka, :test_launch_slots, 1)
    gate = start_supervised!({LaunchGate, name: false})
    {:ok, lock} = Slots.take(:launch, 1, 0)
    ran = self()

    assert {_, {:error, :gate_busy}} =
             LaunchGate.run_timed(fn -> send(ran, :ran) end, gate, :start, 200)

    refute_received :ran
    Flock.release(lock)
  end

  test "build slot lease fails busy while another node holds the slot directory", %{root: root} do
    repo = Path.join(root, "repo")
    File.mkdir_p!(repo)
    git!(repo, ~w(init -q -b main))
    git!(repo, ~w(config user.email t@t))
    git!(repo, ~w(config user.name t))
    File.write!(Path.join(repo, "f"), "1")
    git!(repo, ~w(add f))
    git!(repo, ["commit", "-q", "-m", "c1"])
    sha = git!(repo, ~w(rev-parse HEAD))
    start_supervised!({BuildSlots, cache_dir: Path.join(root, "cache"), k: 1})

    {:ok, a} = BuildSlots.lease(repo, "stable", sha)
    # another node cannot take the same slot while this lease is held
    assert {:error, :busy} = Flock.take(Path.join(a.dir, ".polianka-slot.lock"))
    :ok = BuildSlots.release(a, sha)
    assert {:ok, b} = BuildSlots.lease(repo, "stable", sha)
    :ok = BuildSlots.release(b, sha)
  end

  defp git!(dir, args) do
    {out, 0} = System.cmd("git", args, cd: dir, stderr_to_stdout: true, env: [])
    String.trim(out)
  end
end
