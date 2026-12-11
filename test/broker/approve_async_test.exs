defmodule Polianka.Broker.ApproveAsyncTest do
  use ExUnit.Case, async: true
  import ExUnit.CaptureLog
  alias Polianka.Broker

  @moduletag :tmp_dir

  defp start(ctx, opts) do
    name = :"broker_async_#{System.unique_integer([:positive])}"

    base = [
      name: name,
      data_dir: Path.join(ctx.tmp_dir, "data"),
      writable_roots: [ctx.tmp_dir],
      deliver: fn _s, _r -> :ok end
    ]

    {:ok, pid} = Broker.start_link(Keyword.merge(base, opts))
    on_exit(fn -> if Process.alive?(pid), do: Process.exit(pid, :kill) end)
    name
  end

  defp work(ctx) do
    w = Path.join(ctx.tmp_dir, "work")
    File.mkdir_p!(w)
    w
  end

  # known pre-existing failure: slow grant write takes 2.3 s under host load (passes alone)
  test "a slow grant write does not hold up other sessions' broker calls", ctx do
    me = self()

    b =
      start(ctx,
        create_grant: fn _s, _gr ->
          send(me, {:grant_writing, self()})

          receive do
            :release -> :ok
          after
            10_000 -> :ok
          end
        end
      )

    w = work(ctx)
    {:ask, %{"id" => id}} = Broker.request(b, "s", %{argv: ["true"], cwd: w, class: "publish"})
    approver = Task.async(fn -> Broker.approve(b, id, "lili", "topic24") end)
    # the approver task may take over 1 s to reach the grant write under 8-BEAM load
    assert_receive {:grant_writing, writer}, 10_000

    # the grant write is still blocked when the other session's request answers; no timing budget, so load cannot flake it
    assert {:ask, _} = Broker.request(b, "s2", %{argv: ["false"], cwd: w, class: "publish"})
    send(writer, :release)
    assert {:ok, _} = Task.await(approver, 5_000)
  end

  test "a failed grant write settles the ask as failed, so no card-less row stays open", ctx do
    b = start(ctx, create_grant: fn _s, _gr -> raise "disk full" end)
    w = work(ctx)
    {:ask, %{"id" => id}} = Broker.request(b, "s", %{argv: ["true"], cwd: w, class: "publish"})

    capture_log(fn ->
      assert {:error, {:approve_failed, _}} = Broker.approve(b, id, "lili", "topic24")
    end)

    assert %{"state" => "failed", "result" => %{"output_tail" => "approval failed, not run" <> _}} =
             Broker.get(b, id)

    assert {:ok, %{state: "failed"}} = Broker.approve(b, id, "lili", "topic24")
    assert {:ask, _} = Broker.request(b, "s3", %{argv: ["sh"], cwd: w, class: "publish"})
  end
end
