defmodule Polianka.Tools.GoldenTest do
  @moduledoc """
  Tool arguments reconstructed from events the TS tools recorded in a hub.db copy
  (var/import/hub.db: post.created, ask.created, intent.recorded, result.created;
  extracted once into fixtures/golden_args.json) must pass our schemas and reach the
  outbox unchanged.
  """
  use ExUnit.Case, async: true

  @fixtures Path.join(__DIR__, "fixtures/golden_args.json") |> File.read!() |> JSON.decode!()

  test "recorded TS tool calls validate and are forwarded verbatim" do
    me = self()

    ctx = %{
      session_id: "s_g",
      topic: "t",
      # recorded local paths are not on this machine: no attachment upload
      raw_attachments: true,
      outbox: fn f ->
        send(me, {:outbox, f})
        :ok
      end,
      # blocking asks wait for core
      core: fn f, _ ->
        send(me, {:outbox, f})
        {:ok, %{"ask" => "a_x"}}
      end
    }

    assert length(@fixtures) >= 100

    for %{"tool" => tool, "args" => args, "src" => src} <- @fixtures do
      assert {:ok, %{"details" => _}} = Polianka.Tools.call(ctx, tool, args), src
      assert_received {:outbox, %{"tool" => ^tool, "args" => ^args}}
    end
  end
end
