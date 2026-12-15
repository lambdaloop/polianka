defmodule PoliankaWeb.SessionTopicLookupTest do
  use ExUnit.Case, async: false
  alias PoliankaWeb.{Fixtures, Read}

  setup_all do
    Fixtures.start_core()
    :ok
  end

  setup do
    Read.init_cache()
    u = System.unique_integer([:positive])
    {:ok, tid: "t_lookup#{u}", other: "t_elsewhere#{u}", child: "s_lookup#{u}"}
  end

  defp hello(tid),
    do:
      Fixtures.ev("s_hello", "topic.hello", %{
        "topic" => %{"id" => tid, "name" => tid, "title" => tid, "root_session" => "s_hello"},
        "host" => "h",
        "gen" => "g1"
      })

  defp spawned(child) do
    Fixtures.ev(child, "session.spawned", %{
      "session" => %{
        "id" => child,
        "name" => "worker",
        "title" => "Worker",
        "model" => "openai/gpt",
        "thinking" => "low",
        "status" => "idle"
      }
    })
  end

  defp append(topic, evs), do: {:ok, _} = Polianka.EventStore.append(Fixtures.store(), topic, evs, 5_000)

  test "a node resolves to the topic that spawned it, not one that only holds its later events", c do
    append(c.other, [Fixtures.ev(c.child, "post.created", %{"text" => "hi"})])
    append(c.tid, [hello(c.tid), spawned(c.child)])

    assert {:ok, c.tid} == Read.topic_of(c.child)
    assert {:ok, %{"model" => "openai/gpt"}} = Read.node(c.child)
  end

  test "a cached topic that no longer holds the session is dropped and the session is found", c do
    append(c.tid, [hello(c.tid), spawned(c.child)])
    Read.remember_node(c.child, c.other)

    assert {:ok, %{"model" => "openai/gpt"}} = Read.node(c.child)
    assert {:ok, c.tid} == Read.topic_of(c.child)
  end
end
