defmodule Polianka.Upgrade.CaptureTest do
  @moduledoc """
  `mix upgrade.capture` runs this: it starts each long-lived process of the release the way live_pid_test.exs does and
  writes its state (pids, refs and funs replaced by nil) to test/upgrade/states/<module>_v<vsn>.term. Run it on each
  release before the state shape changes, so old_states_test.exs always has the previous release's state to upgrade from.
  """
  use ExUnit.Case, async: false
  @moduletag :capture

  alias PoliankaWeb.Fixtures

  @dir Path.expand("states", __DIR__)

  defp scrub(t) when is_pid(t) or is_reference(t) or is_function(t) or is_port(t), do: nil
  defp scrub(%{__struct__: s} = t), do: struct(s, t |> Map.from_struct() |> scrub())
  defp scrub(t) when is_map(t), do: Map.new(t, fn {k, v} -> {scrub(k), scrub(v)} end)
  defp scrub(t) when is_list(t), do: Enum.map(t, &scrub/1)
  defp scrub(t) when is_tuple(t), do: t |> Tuple.to_list() |> scrub() |> List.to_tuple()
  defp scrub(t), do: t

  defp write!(file, mod, pid) do
    state = pid |> :sys.get_state() |> scrub()
    body = "# state of #{inspect(mod)} captured by mix upgrade.capture\n" <> inspect(state, limit: :infinity, printable_limit: :infinity, pretty: true) <> "\n"
    File.mkdir_p!(@dir)
    File.write!(Path.join(@dir, file), body)
    assert {_, _} = Code.eval_string(body)
  end

  test "Actions.Server" do
    pid = start_supervised!({Polianka.Actions.Server, [repo: Fixtures.tmp_dir!("cap_actions")]})
    write!("actions_server_v2.term", Polianka.Actions.Server, pid)
  end

  test "Root.Server" do
    pid = start_supervised!({Polianka.Root.Server, [dir: Fixtures.tmp_dir!("cap_root"), topic: "cap-root-#{System.unique_integer([:positive])}"]})
    write!("root_server_v2.term", Polianka.Root.Server, pid)
  end

  test "Core.ToolHandler" do
    Fixtures.start_core()
    dir = Fixtures.tmp_dir!("cap_th")
    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    name = :"cap_store_#{System.unique_integer([:positive])}"
    {:ok, _} = start_supervised({Polianka.EventStore, path: Path.join(dir, "core.db"), name: name, segment_ms: :off, disk_ms: :off, backup_hour: :off}, id: name)
    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    srv = :"cap_th_#{System.unique_integer([:positive])}"
    pid = start_supervised!({Polianka.Core.ToolHandler, name: srv, store: name, checkpoint: false})
    write!("core_tool_handler_v1.term", Polianka.Core.ToolHandler, pid)
  end
end
