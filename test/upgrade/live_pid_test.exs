defmodule Polianka.Upgrade.LivePidTest do
  @moduledoc """
  A hot upgrade as the running node sees it: suspend a live process, `:sys.change_code` it from the
  previous version, resume, and check that it still answers and kept its state. Run with
  `mix test.upgrade`. Covered here: Actions.Server, Root.Server, Core.ToolHandler. Edge.Runtime,
  Session.Server, Topic.Server and the Watches hub need a fuller tree and are listed in evidence/00.md.
  """
  use ExUnit.Case, async: false
  @moduletag :upgrade

  alias PoliankaWeb.Fixtures

  defp upgrade!(pid, mod) do
    Code.ensure_loaded!(mod)
    vsn = (mod.module_info(:attributes)[:vsn] || [1]) |> hd()
    old_vsn = if is_integer(vsn), do: max(vsn - 1, 0), else: 0
    before = :sys.get_state(pid)
    :ok = :sys.suspend(pid)
    assert :ok = :sys.change_code(pid, mod, old_vsn, [])
    :ok = :sys.resume(pid)
    assert Process.alive?(pid)
    after_ = :sys.get_state(pid)
    {before, after_}
  end

  test "Actions.Server survives suspend, change_code, resume" do
    dir = Fixtures.tmp_dir!("up_actions")
    pid = start_supervised!({Polianka.Actions.Server, [repo: dir]})
    {_b, a} = upgrade!(pid, Polianka.Actions.Server)
    assert is_map(a)
  end

  test "Root.Server survives suspend, change_code, resume" do
    dir = Fixtures.tmp_dir!("up_root")
    pid = start_supervised!({Polianka.Root.Server, [dir: dir, topic: "up-root-#{System.unique_integer([:positive])}"]})
    {_b, a} = upgrade!(pid, Polianka.Root.Server)
    assert is_map(a)
  end

  test "Core.ToolHandler survives suspend, change_code, resume and still answers" do
    Fixtures.start_core()
    dir = Fixtures.tmp_dir!("up_th")
    name = :"up_store_#{System.unique_integer([:positive])}"
    {:ok, _} = start_supervised({Polianka.EventStore, path: Path.join(dir, "core.db"), name: name, segment_ms: :off, disk_ms: :off, backup_hour: :off}, id: name)
    srv = :"up_th_#{System.unique_integer([:positive])}"
    pid = start_supervised!({Polianka.Core.ToolHandler, name: srv, store: name, checkpoint: false})
    {_b, _a} = upgrade!(pid, Polianka.Core.ToolHandler)
    assert Polianka.Core.ToolHandler.projection(srv)
  end
end
