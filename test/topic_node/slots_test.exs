defmodule Polianka.TopicNode.SlotsTest do
  use ExUnit.Case, async: false

  alias Polianka.Flags
  alias Polianka.TopicNode.{Flock, Slots}

  setup do
    dir = Path.join(System.tmp_dir!(), "pe_slots_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    old_dir = System.get_env("POLIANKA_SLOT_DIR")
    old_cfg = Application.get_env(:polianka, :topic_node)
    System.put_env("POLIANKA_SLOT_DIR", Path.join(dir, "run"))

    on_exit(fn ->
      restore_env("POLIANKA_SLOT_DIR", old_dir)
      restore(:topic_node, old_cfg)
      :persistent_term.erase({Flags, :topic_node_locks})
      File.rm_rf(dir)
    end)

    {:ok, dir: dir}
  end

  defp restore_env(key, nil), do: System.delete_env(key)
  defp restore_env(key, v), do: System.put_env(key, v)

  defp restore(key, nil), do: Application.delete_env(:polianka, key)
  defp restore(key, v), do: Application.put_env(:polianka, key, v)

  defp enable do
    Application.put_env(:polianka, :topic_node, id: "slots_t")
    Flags.put_local(:topic_node_locks, "slots_t", true)
  end

  test "off by default: no lock files, fun runs at once", %{dir: dir} do
    refute Slots.enabled?()
    assert :done = Slots.with_slot(:launch, 1, 0, fn -> :done end)
    refute File.exists?(Path.join(dir, "run"))
  end

  test "a node without the flag, or outside a topic node, is not enabled" do
    Application.put_env(:polianka, :topic_node, id: "slots_t")
    refute Slots.enabled?()
    Application.delete_env(:polianka, :topic_node)
    Flags.put_local(:topic_node_locks, "slots_t", true)
    refute Slots.enabled?()
  end

  test "take hands out at most `limit` slots and frees one on release" do
    enable()
    assert {:ok, a} = Slots.take(:launch, 2, 0)
    assert {:ok, b} = Slots.take(:launch, 2, 0)
    assert {:error, :busy} = Slots.take(:launch, 2, 150)
    Flock.release(a)
    assert {:ok, c} = Slots.take(:launch, 2, 0)
    Flock.release(b)
    Flock.release(c)
  end

  test "never more than N run at once across many callers" do
    enable()
    {:ok, counter} = Agent.start_link(fn -> {0, 0} end)

    results =
      for _ <- 1..8 do
        Task.async(fn ->
          Slots.with_slot(:build, 3, 30_000, fn ->
            Agent.update(counter, fn {n, max} -> {n + 1, max(max, n + 1)} end)

            receive do
            after
              120 -> :ok
            end

            Agent.update(counter, fn {n, max} -> {n - 1, max} end)
            :ran
          end)
        end)
      end

    assert Enum.all?(results, &(Task.await(&1, 60_000) == :ran))
    assert {0, max} = Agent.get(counter, & &1)
    assert max in 1..3
  end

  test "no slot in time: fun does not run and gate_busy comes back" do
    enable()
    {:ok, a} = Slots.take(:launch, 1, 0)
    assert {:error, :gate_busy} = Slots.with_slot(:launch, 1, 100, fn -> flunk("must not run") end)
    Flock.release(a)
  end

  test "hold keeps a lock for its owner and frees it on release or on the owner's death", %{dir: dir} do
    path = Path.join(dir, "slot.lock")
    assert {:ok, h} = Slots.hold(path, self())
    assert Flock.held?(path)
    assert {:error, :busy} = Slots.hold(path, self())
    Slots.release_hold(h)
    Polianka.TestWait.until(fn -> not Flock.held?(path) end)

    parent = self()

    {owner, mon} =
      spawn_monitor(fn ->
        {:ok, _} = Slots.hold(path, self())
        send(parent, :held)

        receive do
          :stop -> :ok
        end
      end)

    assert_receive :held, 5_000
    assert Flock.held?(path)
    Process.exit(owner, :kill)
    assert_receive {:DOWN, ^mon, _, _, _}
    Polianka.TestWait.until(fn -> not Flock.held?(path) end)
  end

  test "the repo lock sits in the git common dir and is held only while fun runs", %{dir: dir} do
    repo = Path.join(dir, "repo")
    File.mkdir_p!(repo)
    {_, 0} = System.cmd("git", ["init", "-q", repo], env: [])
    lock = Path.join([repo, ".git", "polianka-wt.lock"])

    # off: no lock file at all
    assert :x = Slots.with_repo_lock(repo, fn -> :x end)
    refute File.exists?(lock)

    enable()

    assert :y =
             Slots.with_repo_lock(repo, fn ->
               assert Flock.held?(lock)
               :y
             end)

    Polianka.TestWait.until(fn -> not Flock.held?(lock) end)
  end

  test "a path that is not a git repo just runs fun", %{dir: dir} do
    enable()
    assert :z = Slots.with_repo_lock(Path.join(dir, "nothing"), fn -> :z end)
  end
end
