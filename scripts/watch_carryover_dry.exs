# Dry run of the watch v3 carryover against a COPY of a core.db (read-only). Never point it at the live db.
# mix run --no-start scripts/watch_carryover_dry.exs /tmp/copy/core.db
alias Exqlite.Sqlite3
alias Polianka.{Projection, EventStore.Reader, Watches.Core}
[path] = System.argv()
if String.contains?(path, "polianka-data"), do: raise("refusing to open live data: #{path}")
{:ok, db} = Sqlite3.open(path, mode: :readonly)
{:ok, st} = Sqlite3.prepare(db, "select rowid,id,topic,seq,node,gen,ts,received_at,type,class,takeaway,origin,v,payload,ext_seq from events order by topic, rowid")
rows = Stream.repeatedly(fn -> Sqlite3.step(db, st) end) |> Enum.take_while(&match?({:row, _}, &1)) |> Enum.map(fn {:row, r} -> r end)
now = System.system_time(:millisecond)

res =
  rows |> Enum.map(&Reader.decode/1) |> Enum.group_by(& &1["topic"]) |> Enum.flat_map(fn {topic, evs} ->
    proj = Enum.reduce(evs, Projection.new(), &Projection.apply(&2, &1))
    armed = Projection.rows(proj, "watches") |> Enum.filter(&((&1["state"] || "armed") == "armed")) |> Enum.sort_by(&{&1["created_at"] || "", &1["id"]})
    {out, _} =
      Enum.map_reduce(armed, MapSet.new(), fn row, taken ->
        r = try do Core.carryover(row, now, min_every: 15, taken: taken) rescue e -> {:failed, row, Exception.message(e)} end
        case r do
          {:ok, w, conv?} -> {{topic, if(conv?, do: :converted, else: :started), w, nil}, MapSet.put(taken, w["name"])}
          {:close, w, why} -> {{topic, :closed, w, why}, taken}
          {:failed, w, why} -> {{topic, :failed, w, why}, taken}
        end
      end)
    out
  end)

for {topic, k, w, why} <- res, do: IO.puts("#{topic} #{w["id"]} #{w["name"]} owner=#{w["owner"]} -> #{k}#{if why, do: ": " <> why, else: ""}")
c = Enum.frequencies_by(res, &elem(&1, 1))
IO.puts("armed=#{length(res)} converted=#{c[:converted] || 0} started_v3=#{c[:started] || 0} closed=#{c[:closed] || 0} failed=#{c[:failed] || 0}")
