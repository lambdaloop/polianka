defmodule Polianka.Root.Server.OutboxNoticeTest do
  use ExUnit.Case, async: true
  alias Polianka.Root.Server.Outbox

  test "a not-delivered reason drops the quoted message, so retries cannot nest the previous notice" do
    inner = "[polianka] manager message not delivered ({:error, \"dead after 1 attempts\"}); kept\nhello"

    err =
      {:error,
       "dead after 1 attempts: native_crash: exited in: :gen_statem.call({:via, Registry, {Polianka.Registry, {:session, \"s_1\"}}}, {:send_message, #{inspect(inner)}}, 15000)\n    ** (EXIT) no process"}

    r = Outbox.undelivered_reason(err)
    refute r =~ "send_message"
    refute r =~ "[polianka]"
    assert r =~ "dead after 1 attempts"
    assert String.length(r) <= 160

    # feeding a notice built from the reason back in does not grow it
    again =
      Outbox.undelivered_reason(
        {:error, "dead: #{r} {:send_message, \"[polianka] manager message not delivered (#{r})\"}"}
      )

    assert String.length(again) <= 160
  end
end
