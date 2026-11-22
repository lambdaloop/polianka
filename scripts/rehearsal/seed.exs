# Evaluated INSIDE the live node through `bin/polianka rpc` (see jcode_copy.sh):
#   Code.eval_string(File.read!(".../seed.exs"), seed: SEED_JSONL, folder: PROJ, slug: SLUG)
# (a binding, so nothing global such as the node's env is touched).
# Appends the exported history (seed_export.py) to the copy topic as hub-origin events,
# placeholders __TOPIC__ / __MANAGER__ replaced by the copy's topic id and manager id.
# Writes "<seed>.done" with the topic id; a second run refuses (no double seeding).
done = seed <> ".done"

result =
  cond do
    File.exists?(done) ->
      %{"ok" => false, "error" => "already seeded: " <> File.read!(done)}

    true ->
      {:ok, t} = Polianka.Adopt.TsTopic.read(folder, slug)
      tid = t.entry["topic_id"]
      mgr = t.root_session || t.entry["root_session_id"]
      {:ok, _} = Polianka.Topic.ensure_started(tid)

      evs =
        seed
        |> File.stream!()
        |> Stream.map(&String.replace(&1, "__TOPIC__", tid))
        |> Stream.map(&String.replace(&1, "__MANAGER__", mgr))
        |> Enum.map(&JSON.decode!/1)

      n =
        evs
        |> Enum.chunk_every(200)
        |> Enum.reduce(0, fn chunk, acc ->
          {:ok, seqs} = Polianka.Topic.append(tid, chunk, 60_000)
          acc + length(seqs)
        end)

      File.write!(done, tid)
      %{"ok" => true, "topic" => tid, "manager" => mgr, "appended" => n}
  end

IO.puts("RH_JSON " <> JSON.encode!(result))
