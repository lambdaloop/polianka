defmodule Polianka.Broker.DedupeTest do
  # a repeated identical request reuses the pending card instead of making another one
  use ExUnit.Case, async: true
  alias Polianka.Broker
  alias Polianka.Broker.Glue

  @moduletag :tmp_dir

  defp start(ctx) do
    me = self()

    opts =
      Glue.broker_opts(
        name: nil,
        data_dir: Path.join(ctx.tmp_dir, "data"),
        writable_roots: fn _ -> [ctx.tmp_dir] end,
        grants: fn _sid, _topic -> [] end,
        create_grant: fn _sid, _gr -> :ok end,
        emit: fn type, m -> send(me, {:event, type, m}) end,
        deliver: fn sid, r -> send(me, {:delivered, sid, r}) end,
        exec: fn _argv, _ -> %{code: 0} end
      )

    {:ok, pid} = Broker.start_link(opts)
    on_exit(fn -> if Process.alive?(pid), do: Process.exit(pid, :kill) end)
    pid
  end

  defp req(ctx, o \\ %{}),
    do:
      Map.merge(
        %{
          "argv" => ["rm", "-rf", "build"],
          "cwd" => ctx.tmp_dir,
          "class" => "jobs",
          "paths" => [],
          "reason" => "r",
          "topic" => "t1"
        },
        o
      )

  test "the same session, class, argv, cwd and paths share one pending card", ctx do
    b = start(ctx)
    assert {:ask, %{"id" => id}} = Broker.request(b, "s1", req(ctx))
    assert {:attached, ^id} = Broker.request(b, "s1", req(ctx))
    assert {:attached, ^id} = Broker.request(b, "s1", req(ctx))
  end

  test "another session, argv, class or paths gets its own card", ctx do
    b = start(ctx)
    assert {:ask, %{"id" => id}} = Broker.request(b, "s1", req(ctx, %{"paths" => [ctx.tmp_dir]}))
    assert {:ask, %{"id" => id2}} = Broker.request(b, "s2", req(ctx, %{"paths" => [ctx.tmp_dir]}))
    assert {:ask, %{"id" => id3}} = Broker.request(b, "s1", req(ctx, %{"paths" => [Path.join(ctx.tmp_dir, "build")]}))

    assert {:ask, %{"id" => id4}} =
             Broker.request(b, "s1", req(ctx, %{"paths" => [ctx.tmp_dir], "argv" => ["rm", "x"]}))

    assert length(Enum.uniq([id, id2, id3, id4])) == 4
    assert {:attached, ^id} = Broker.request(b, "s1", req(ctx, %{"paths" => [ctx.tmp_dir]}))
  end
end
