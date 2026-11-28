defmodule Polianka.TestLease do
  @moduledoc """
  Test helper: renews a topic's root lease the way its jcode TUI does (the `topic_attach` heartbeat).

  Starts of sessions and roots are refused while a topic is unattached (see Polianka.Edge.Runtime.Lease), so tests
  that start work in a topic attach it first. The lease gate itself is covered by test/edge/topic_attach_test.exs.
  The lease is made long so a slow test cannot lapse it mid-run.
  """

  alias Polianka.Edge.Runtime

  @doc "Attach each topic of the runtime `rt` (a name or pid), with a lease that outlives the test."
  def hold(rt, topics) do
    Polianka.Config.put_test(:root_lease_ms, 3_600_000)

    for topic <- List.wrap(topics) do
      %{"accepted" => true} = Runtime.handle(rt, %{"op" => "topic_attach", "topic" => topic, "pid" => 4242})
    end

    :ok
  end
end
