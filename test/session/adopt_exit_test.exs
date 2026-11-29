defmodule Polianka.Session.AdoptExitTest do
  use ExUnit.Case, async: true

  alias Polianka.Session.Server.Lifecycle

  test "B196: a connection that is gone at adopt time is a failed connect, not a crash" do
    conn = spawn(fn -> :ok end)
    ref = Process.monitor(conn)
    assert_receive {:DOWN, ^ref, _, _, _}

    d = %{id: "s1", conn: conn, task: nil, jsid: "j1", why: nil}
    mref = make_ref()

    assert {:next_state, :errored, %{why: {:connect_failed, {:adopt, {:exit, _}}}}} =
             Lifecycle.task_result(mref, {:ok, :sock, %{}, :attached, []}, d)
  end
end
