defmodule Polianka.Topic.SpecApprovalNoticeTest do
  # A manager's approval of a build spec must reach the filing session: no folder, a second approve and a dead
  # answer each leave a visible event (and the notice), never a silent close.
  use ExUnit.Case, async: false

  alias Polianka.Tools.Files
  alias Polianka.Topic

  setup_all do
    unless Process.whereis(Polianka.Topics),
      do: start_supervised!({DynamicSupervisor, name: Polianka.Topics, strategy: :one_for_one})

    unless Process.whereis(Polianka.PubSub), do: start_supervised!({Phoenix.PubSub, name: Polianka.PubSub})
    dir = Path.join(System.tmp_dir!(), "pe_spec_notice_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    store = :spec_notice_store

    start_supervised!(
      {Polianka.EventStore,
       path: Path.join(dir, "core.db"), name: store, segment_ms: :off, disk_ms: :off, backup_hour: :off}
    )

    Application.put_env(:polianka, Polianka.Topic,
      store: Polianka.EventStore,
      store_name: store,
      projection: Polianka.Projection,
      blobs: Polianka.Blobs
    )

    :ok
  end

  setup do
    me = self()

    Application.put_env(:polianka, :test_native_command_sender, fn edge, id, frame ->
      send(me, {:native, self(), edge, id, frame})

      receive do
        {:reply, r} -> r
      after
        2000 -> {:error, "no reply"}
      end
    end)

    on_exit(fn -> Application.delete_env(:polianka, :test_native_command_sender) end)
    :ok
  end

  defp create(name) do
    me = self()

    {:ok, r} =
      Topic.create(name,
        host: "edge-a",
        command: fn e, idem_key, cmd ->
          send(me, {:spawn, e, idem_key, cmd})
          {:ok, "pending"}
        end
      )

    r
  end

  defp hello(t, m, dir) do
    %{
      "type" => "topic.hello",
      "node" => m,
      "payload" => %{
        "host" => "edge-a",
        "native" => true,
        "topic" => %{"id" => t, "name" => t, "root_session" => m, "folder" => dir}
      }
    }
  end

  defp new_dir(rel) do
    dir = Path.join(System.tmp_dir!(), "pe_spec_dir_#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(dir, Path.dirname(rel)))
    File.write!(Path.join(dir, rel), File.read!(Path.expand("../tools/files/good_spec.md", __DIR__)))
    on_exit(fn -> File.rm_rf(dir) end)
    dir
  end

  defp receive_ask do
    receive do
      {:ev, "ask.created", _, p, _} -> p
      {:ev, _, _, _, _} -> receive_ask()
    after
      1000 -> flunk("no ask")
    end
  end

  # the spec is filed by a session in `dir` and its ask is put on the topic
  defp submit_spec(t, m, dir, rel, opts \\ []) do
    ctx = %{
      session_id: m,
      topic: t,
      repo: dir,
      cwd: dir,
      emit: fn ty, n, p, k -> send(self(), {:ev, ty, n, p, k}) end
    }

    {:ok, _} = Files.call(ctx, "hub_spec", %{"op" => "submit", "path" => rel})
    ask = receive_ask()
    # an ask filed before the gate recorded its folder carries no gate repo
    ask = if opts[:old_card], do: update_in(ask, ["gate"], &Map.delete(&1, "repo")), else: ask
    {:ok, _} = Topic.append(t, [%{"type" => "ask.created", "node" => m, "payload" => ask}])
    {ctx, ask}
  end

  defp approve(t, m, ask) do
    Topic.command(t, %{
      "op" => "answer_ask",
      "node" => m,
      "args" => %{"ask" => ask["id"], "option" => "approve"},
      "actor" => "human",
      "via" => "web"
    })
  end

  # the event types the topic broadcast within `ms` after the call (subscribe first)
  defp event_types(ms, acc \\ []) do
    receive do
      {:events, evs} -> event_types(ms, acc ++ Enum.map(evs, & &1["type"]))
    after
      ms -> acc
    end
  end

  test "a spec approval on a topic with no folder tells the session why and records a gate event" do
    %{topic: t, manager: m} = create("nofolder #{System.unique_integer([:positive])}")
    rel = "dev/specs/widget.md"
    dir = new_dir(rel)
    {ctx, ask} = submit_spec(t, m, dir, rel, old_card: true)
    :ok = Phoenix.PubSub.subscribe(Polianka.PubSub, "topic:" <> t)

    {:ok, c} = approve(t, m, ask)
    assert_receive {:native, task, "edge-a", _, %{"op" => "answer_ask", "args" => %{"extra" => extra}}}, 5_000
    assert extra =~ "could not be applied"
    send(task, {:reply, {:ok, %{"accepted" => true}}})
    {:ok, _} = Topic.await_command(t, c["id"], 2000)

    assert "build.gate_failed" in event_types(300)
    refute Files.get(ctx, rel)["state"] == "approved"
  end

  test "a second approve while the first answer is not yet receipted re-sends the notice instead of closing it" do
    %{topic: t, manager: m} = create("double #{System.unique_integer([:positive])}")
    rel = "dev/specs/widget.md"
    dir = new_dir(rel)
    {:ok, _} = Topic.append(t, [hello(t, m, dir)])
    {ctx, ask} = submit_spec(t, m, dir, rel)

    {:ok, c} = approve(t, m, ask)
    assert_receive {:native, task, "edge-a", _, %{"op" => "answer_ask"}}, 5_000

    assert {:error, {:notice_resent, _}} = approve(t, m, ask)

    send(task, {:reply, {:ok, %{"accepted" => true}}})
    {:ok, _} = Topic.await_command(t, c["id"], 2000)
    assert Files.get(ctx, rel)["state"] == "approved"
  end

  test "a spec approval the edge rejects for good is recorded as undelivered, not silently closed" do
    %{topic: t, manager: m} = create("dead #{System.unique_integer([:positive])}")
    rel = "dev/specs/widget.md"
    dir = new_dir(rel)
    {:ok, _} = Topic.append(t, [hello(t, m, dir)])
    {_ctx, ask} = submit_spec(t, m, dir, rel)
    :ok = Phoenix.PubSub.subscribe(Polianka.PubSub, "topic:" <> t)

    {:ok, _c} = approve(t, m, ask)
    assert_receive {:native, task, "edge-a", _, %{"op" => "answer_ask"}}, 5_000
    send(task, {:reply, {:error, "bad request"}})

    assert "spec.answer_undelivered" in event_types(1000)
  end

  test "a second approve after the edge rejected the answer for good re-issues the notice as a new command" do
    %{topic: t, manager: m} = create("redo #{System.unique_integer([:positive])}")
    rel = "dev/specs/widget.md"
    dir = new_dir(rel)
    {:ok, _} = Topic.append(t, [hello(t, m, dir)])
    {ctx, ask} = submit_spec(t, m, dir, rel)
    :ok = Phoenix.PubSub.subscribe(Polianka.PubSub, "topic:" <> t)

    {:ok, first} = approve(t, m, ask)
    assert_receive {:native, task, "edge-a", _, %{"op" => "answer_ask"}}, 5_000
    send(task, {:reply, {:error, "bad request"}})
    assert "spec.answer_undelivered" in event_types(1000)

    {:ok, second} = approve(t, m, ask)
    assert second["id"] != first["id"]
    assert_receive {:native, task2, "edge-a", _, %{"op" => "answer_ask", "args" => %{"option" => "approve"}}}, 5_000
    send(task2, {:reply, {:ok, %{"accepted" => true}}})
    {:ok, _} = Topic.await_command(t, second["id"], 2000)
    assert Files.get(ctx, rel)["state"] == "approved"
  end

  test "a spec approval applies in the folder it was filed from when the topic folder lacks the build gate" do
    %{topic: t, manager: m} = create("gaterepo #{System.unique_integer([:positive])}")
    rel = "dev/specs/widget.md"
    filed = new_dir(rel)
    elsewhere = new_dir("dev/specs/other.md")
    {:ok, _} = Topic.append(t, [hello(t, m, elsewhere)])
    {ctx, ask} = submit_spec(t, m, filed, rel)
    assert get_in(ask, ["gate", "repo"]) == filed

    {:ok, c} = approve(t, m, ask)
    assert_receive {:native, task, "edge-a", _, %{"op" => "answer_ask"}}, 5_000
    send(task, {:reply, {:ok, %{"accepted" => true}}})
    {:ok, _} = Topic.await_command(t, c["id"], 2000)
    assert Files.get(ctx, rel)["state"] == "approved"
  end
end
