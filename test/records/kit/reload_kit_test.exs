defmodule Polianka.Records.Kit.ReloadKitTest do
  # The shared reconciler property on `reload` requests (hub release runs). One named fake hub: not async.
  use ExUnit.Case, async: false
  use ExUnitProperties

  @moduletag :capture_log

  import Polianka.Records.ReconcilerKit.Property

  alias Polianka.Records.Requests.Reload

  defmodule W do
    @moduledoc """
    Fake hub release host, shaped like `HubRun.launch/3` and `HubRun.verdict/2`: a start writes the verdict file
    (`running`) before it answers, a start of an id whose file exists runs nothing, and a started run is `done` at
    its second verdict read.
    """
    def reset do
      if pid = Process.whereis(__MODULE__), do: Agent.stop(pid)
      {:ok, _} = Agent.start(fn -> %{starts: [], reads: %{}} end, name: __MODULE__)
      :ok
    end

    def starts, do: Agent.get(__MODULE__, &Enum.reverse(&1.starts))

    def start(id, _data, _opts) do
      Agent.get_and_update(__MODULE__, fn s ->
        if Map.has_key?(s.reads, id),
          do: {{:ok, :already}, s},
          else: {{:ok, :started}, %{s | starts: [id | s.starts], reads: Map.put(s.reads, id, 0)}}
      end)
    end

    def verdict(id, _opts) do
      Agent.get_and_update(__MODULE__, fn s ->
        case s.reads do
          %{^id => 0} -> {%{"state" => "running", "req_id" => id}, put_in(s.reads[id], 1)}
          %{^id => _} -> {%{"state" => "done", "ok" => true, "exit" => 0, "line" => "ran", "req_id" => id}, s}
          _ -> {nil, s}
        end
      end)
    end
  end

  defp adapter do
    %{
      reconciler: Reload,
      kinds: ["reload"],
      writer: "hub",
      owner: "hub",
      setup: fn store ->
        W.reset()
        %{store: store, fx: W}
      end,
      write: fn ctx, _slot, n ->
        id = "hub-run-k#{n}"
        {:ok, _} = Reload.submit(ctx.store, "hub", "hub", id, %{"action" => "restart"}, topic: "t1")
        {"reload", id}
      end,
      check: fn ctx ->
        starts = W.starts()
        assert starts == Enum.uniq(starts), "a hub run was started more than once: #{inspect(starts)}"

        # the fake host never refuses and every run ends ok: no request ends failed, a done one was started
        for {"reload", id} <- ctx.keys, r = Polianka.Records.Requests.get(ctx.store, "reload", id) do
          refute r.state == "failed", "reload #{id} ended failed: #{r.reason}"
          if r.state == "done", do: assert(id in starts and r.data["result"]["ok"] == true)
        end
      end,
      effects: fn _ctx -> W.starts() end
    }
  end

  # Every fault, the kill between the start and its `running` write included: the verdict file is the start's
  # memory, so the next pass follows the run instead of starting it again.
  property "reload requests pass the reconciler kit" do
    check_reconciler(adapter())
  end
end
