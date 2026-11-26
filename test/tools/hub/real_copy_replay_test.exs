defmodule Polianka.Tools.Hub.RealCopyReplayTest do
  # Step 05d proof on a COPY of core.db: every topic of the copy is loaded per topic and answers read-only
  # agent tools through Polianka.Tools.Dispatch (one Topic.Server per topic, no global handler).
  #
  #   REPLAY_DB=/tmp/s19/core-copy.db mix test test/tools/hub/real_copy_replay_test.exs --only real_copy
  #
  # The file is copied into the test's tmp dir first, the original is never opened.
  use ExUnit.Case, async: false
  alias Polianka.Core.Indexes
  alias Polianka.EventStore.{Reader, Sql}
  alias Polianka.Test.ToolHost
  alias Polianka.Topic

  @moduletag :tmp_dir
  @moduletag :real_copy
  @moduletag timeout: 900_000

  @tools [{"hub_list", %{}}, {"hub_results", %{}}, {"hub_watches", %{}}, {"ledger_query", %{"query" => "the"}}]

  test "read-only tools answer for every topic of the copy", %{tmp_dir: dir} do
    src = System.get_env("REPLAY_DB") || flunk("set REPLAY_DB to a copy of core.db")
    File.cp!(src, Path.join(dir, "core.db"))
    ToolHost.boot(dir)
    store = ToolHost.store()

    sql = "SELECT #{Enum.join(Sql.event_cols(), ", ")} FROM events WHERE type = 'topic.hello' ORDER BY rowid"
    {:ok, rows} = Reader.q(store, sql, [], 60_000)

    roots =
      rows
      |> Enum.map(&Reader.decode/1)
      |> Map.new(fn ev -> {ev["topic"], get_in(ev, ["payload", "topic", "root_session"])} end)

    n_rebuilt = Indexes.rebuild(store)
    IO.puts("replay copy: #{map_size(roots)} topics, indexes rebuilt from #{inspect(n_rebuilt)} events")
    assert is_integer(n_rebuilt)

    results =
      for {topic, root} <- roots, is_binary(root), {tool, args} <- @tools do
        {:ok, _} = Topic.ensure_started(topic)
        {topic, tool, ToolHost.call(topic, :erlang.unique_integer([:positive]), tool, args, root)}
      end

    bad = for {t, tool, r} <- results, not (is_map(r) and Map.has_key?(r, "ok")), do: {t, tool, r}
    timeouts = for {t, tool, %{"retry" => true} = r} <- results, do: {t, tool, r}
    oks = Enum.count(results, fn {_, _, r} -> r["ok"] == true end)

    IO.puts(
      "replay copy: #{length(results)} tool calls, #{oks} ok, #{length(results) - oks} error replies, #{length(bad)} malformed, #{length(timeouts)} timeouts"
    )

    assert bad == []
    assert timeouts == []
    assert oks > 0
  end
end
