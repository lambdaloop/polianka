defmodule PoliankaWeb.PendingUnsentTest do
  # A send the page waited past its cap is queued and sent again under its idem key, never refused: the write runs
  # on in its task and the hub may still record it, so a "Not sent" toast beside a message that lands misleads Lili.
  use ExUnit.Case, async: false

  alias PoliankaWeb.SessionLive.Pending

  defmodule SlowSend do
    # outlasts the 2 s cap of Data.act, then lands
    def send(_nid, _text, _opts) do
      Process.sleep(2_100)
      Kernel.send(:pending_unsent_test, :write_landed)
      {:ok, "c_late"}
    end
  end

  defmodule FastSend do
    def send(_nid, _text, _opts), do: {:ok, "c_retry"}
  end

  defmodule TimeoutSend do
    # the topic call answered :timeout although the hub went on to record the command
    def send(_nid, _text, _opts), do: {:error, :timeout}
  end

  setup do
    Process.register(self(), :pending_unsent_test)
    :ok
  end

  defp socket(pending \\ []) do
    %Phoenix.LiveView.Socket{assigns: %{__changed__: %{}, nid: "n_unsent", pending: pending, cmds: []}}
  end

  test "a send the page waited past its cap is queued, not refused" do
    Polianka.Config.put_test(:test_web_actions, SlowSend)
    text = "hello while the session is busy"

    assert {:ok, s} = Pending.do_send(socket(), text, "web-q1", :send, %{})
    assert [%{idem: "web-q1", state: :queued, text: ^text, retries: 0}] = s.assigns.pending
    assert s.assigns[:send_error] == nil
    assert_receive :write_landed, 5_000
  end

  test "a queued send the hub never recorded is sent again under the same idem key" do
    Polianka.Config.put_test(:test_web_actions, FastSend)
    it = %{idem: "web-q2", text: "retry me", mode: :send, state: :queued, retries: 0}

    s = Pending.recheck(socket([it]), "n_unsent", "web-q2", it)
    assert [%{idem: "web-q2", state: :sending, cid: "c_retry", retries: 1}] = s.assigns.pending
  end

  test "after the retry limit a queued send that is still unrecorded is left failed, for Resend" do
    Polianka.Config.put_test(:test_web_actions, FastSend)
    it = %{idem: "web-q3", text: "give up", mode: :send, state: :queued, retries: 2}

    s = Pending.recheck(socket([it]), "n_unsent", "web-q3", it)
    assert [%{idem: "web-q3", state: :failed, retries: 2}] = s.assigns.pending
  end

  test "a send whose topic call timed out is queued under its idem key, not refused" do
    Polianka.Config.put_test(:test_web_actions, TimeoutSend)

    assert {:ok, s} = Pending.do_send(socket(), "sent but slow", "web-q4", :send, %{})
    assert [%{idem: "web-q4", state: :queued, retries: 0}] = s.assigns.pending
    assert s.assigns[:send_error] == nil
  end
end
