defmodule JcodeSupervisor.ReloadMarkerTest do
  use ExUnit.Case, async: true

  alias JcodeSupervisor.ReloadMarker

  setup do
    dir = Path.join(System.tmp_dir!(), "jsv-marker-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(dir) end)
    %{dir: dir, env: [{"JCODE_RUNTIME_DIR", dir}]}
  end

  test "path follows JCODE_RUNTIME_DIR, then XDG_RUNTIME_DIR", %{dir: dir, env: env} do
    assert ReloadMarker.path(env) == Path.join(dir, "jcode.reload")
    assert ReloadMarker.path([{"JCODE_RUNTIME_DIR", ""}, {"XDG_RUNTIME_DIR", "/x"}]) == "/x/jcode.reload"
  end

  test "fail without an existing marker creates one", %{dir: dir, env: env} do
    assert :ok = ReloadMarker.fail("/b/jcode", :hello_deadline, env)
    m = JSON.decode!(File.read!(Path.join(dir, "jcode.reload")))
    assert m["phase"] == "failed" and m["request_id"] == "supervisor"
    assert m["detail"] == "reload into /b/jcode failed: no valid hello from the new jcode in time"
    assert {:ok, _, _} = DateTime.from_iso8601(m["timestamp"])
  end

  test "an unwritable runtime dir returns an error instead of raising", %{dir: dir} do
    File.mkdir_p!(dir)
    file = Path.join(dir, "file")
    File.write!(file, "")
    assert {:error, _} = ReloadMarker.fail("/b", {:spawn_failed, :enoent}, [{"JCODE_RUNTIME_DIR", file}])
  end
end
