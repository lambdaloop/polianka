defmodule Polianka.Session.FollowUpSendErrorTest do
  use ExUnit.Case, async: false

  alias Polianka.Session.Server.Delivery

  defmodule FailingHarness do
    def send(_d, _msg), do: {:error, :gone}
  end

  setup do
    Polianka.Config.put_test(:harness, FailingHarness)
    :ok
  end

  @tag :tmp_dir
  test "B198: a follow-up whose send fails stays queued and the session stays idle", %{tmp_dir: home} do
    msg = %{"text" => "hello"}

    d =
      struct(Polianka.Session.Server.Data,
        id: "s198",
        jsid: "j1",
        conn: self(),
        home: home,
        follow_ups: :queue.from_list([msg])
      )

    assert {:next_state, :idle, d2} = Delivery.kick_follow_up(d)
    assert :queue.len(d2.follow_ups) == 1
    assert d2.inflight == []
  end
end
