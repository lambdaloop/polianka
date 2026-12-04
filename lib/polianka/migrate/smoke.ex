defmodule Polianka.Migrate.Smoke do
  @moduledoc """
  Window phase 7: every moved topic boots once in read-only smoke mode (`bin/polianka-node smoke <id>`: no sweep,
  no session boot, no appends, no inbox) and must show what the window recorded: the head of `topic.db` equals the
  head recorded at the drain and the hub replica's position (so nothing is behind), the schema is the one this
  release writes, and `topic.db` is byte-identical before and after (sha256). Up to 4 topics at once.

  The runner is a function so tests can stand in for the node: `o[:smoke_fun]` takes the topic id and returns
  `{:ok, result map}` (the `smoke/result.json` the node wrote) or `{:error, reason}`.
  """
  alias Polianka.EventStore.Reader
  alias Polianka.Topic.Store

  @doc "`:ok` or `{:error, {:smoke_failed, [{topic, reason}]}}`; `heads` is `%{topic => recorded head_seq}`."
  def run(o, topics, heads) do
    failed =
      topics
      |> Task.async_stream(&{&1, check(o, &1, heads[&1])}, max_concurrency: 4, timeout: 180_000, ordered: true)
      |> Enum.flat_map(fn
        {:ok, {t, {:error, why}}} -> [{t, why}]
        {:ok, {_, :ok}} -> []
        {:exit, why} -> [{:unknown, why}]
      end)

    if failed == [], do: :ok, else: {:error, {:smoke_failed, failed}}
  end

  defp check(o, id, head) do
    db = Path.join([o.topics_dir, id, "topic.db"])
    before = sha(db)

    with {:ok, res} <- (o[:smoke_fun] || (&node(o, &1))).(id),
         :ok <- same(res["head_seq"], head, :head_seq),
         :ok <- same(Reader.last_seq(o.store, id), res["head_seq"], :replica_position),
         :ok <- same(res["schema_version"], Store.schema_version(), :schema_version) do
      same(sha(db), before, :topic_db_changed)
    end
  end

  defp same(a, a, _what), do: :ok
  defp same(a, b, what), do: {:error, {what, a, b}}

  defp node(o, id) do
    with {:ok, out} <- node_cmd(o, ["smoke", id]),
         {:ok, %{} = res} <- JSON.decode(String.trim(out)) do
      {:ok, res}
    else
      {:error, _} = e -> e
      other -> {:error, {:bad_result, other}}
    end
  end

  @doc "Run `bin/polianka-node <args>`: `{:ok, output}` or `{:error, {exit code, output}}`. `o.node_fun` stands in for it in tests."
  def node_cmd(%{node_fun: fun}, args) when is_function(fun, 1), do: fun.(args)

  def node_cmd(o, args) do
    case o[:node_bin] || System.get_env("POLIANKA_NODE_BIN") || System.find_executable("polianka-node") do
      nil ->
        {:error, :no_polianka_node}

      bin ->
        case System.cmd(bin, args, env: [{"POLIANKA_TOPICS_DIR", o.topics_dir}], stderr_to_stdout: true) do
          {out, 0} -> {:ok, out}
          {out, code} -> {:error, {code, String.slice(out, -300, 300)}}
        end
    end
  end

  defp sha(path) do
    path
    |> File.stream!(1_048_576)
    |> Enum.reduce(:crypto.hash_init(:sha256), &:crypto.hash_update(&2, &1))
    |> :crypto.hash_final()
  end
end
