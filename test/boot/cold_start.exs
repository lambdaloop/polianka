# Cold-start measurement (docs/cold-start.md). Boots the core role on a COPY of a real core.db
# and records when the first useful page answers and when every topic is warm.
#
#   cp var/l1a_import/core.db /tmp/cs/core.db
#   POLIANKA_DATA=/tmp/cs MIX_ENV=test mix run --no-start test/boot/cold_start.exs
#
# env: CS_SECS (max wait, default 180), CS_TOPIC (page topic; default: most recently written).
# Prints one `cold-start ...` line of millisecond timestamps from application start.
secs = String.to_integer(System.get_env("CS_SECS", "180"))
data = System.fetch_env!("POLIANKA_DATA")
Application.put_env(:polianka, :roles, ["core"])
Application.put_env(:polianka, :data_dir, data)
Application.put_env(:polianka, :warm_topics, true)
Application.put_env(:polianka, :search, false)
Logger.configure(level: :info)

# CS_LOAD=n: n clients keep the single store writer busy from boot on (edges replaying
# snapshots after a restart), each request a full scan of the events table
load = String.to_integer(System.get_env("CS_LOAD", "0"))

loaders =
  for i <- 1..load//1 do
    spawn(fn ->
      Stream.repeatedly(fn ->
        try do
          Polianka.EventStore.Reader.q(
            Polianka.EventStore,
            "SELECT count(*), sum(length(payload)) FROM events WHERE rowid % ?1 = 0 OR payload LIKE '%zz#{i}qq%'",
            [i + 2],
            30_000
          )
        catch
          _, _ -> Process.sleep(5)
        end
      end)
      |> Stream.run()
    end)
  end

t0 = System.monotonic_time(:millisecond)
ms = fn -> System.monotonic_time(:millisecond) - t0 end
{:ok, _} = Application.ensure_all_started(:polianka)
app = ms.()
Polianka.EventStore.await_ready()
store = ms.()

tid =
  System.get_env("CS_TOPIC") ||
    (
      {:ok, [[t]]} =
        Polianka.EventStore.Reader.q(
          Polianka.EventStore,
          "SELECT topic FROM events ORDER BY rowid DESC LIMIT 1",
          [],
          60_000
        )

      t
    )

deadline = t0 + secs * 1_000

poll = fn poll, f ->
  cond do
    f.() -> ms.()
    System.monotonic_time(:millisecond) > deadline -> nil
    true -> Process.sleep(50) && poll.(poll, f)
  end
end

# a user with the topic's tab open reloads it as soon as the socket is back
page = Task.async(fn -> poll.(poll, fn -> match?({:ok, _}, PoliankaWeb.Read.topic(tid, timeout: 5_000)) end) end)
list = Task.async(fn -> poll.(poll, fn -> match?({:ok, [_ | _]}, PoliankaWeb.Read.topics(timeout: 5_000)) end) end)

th =
  Task.async(fn ->
    poll.(poll, fn ->
      try do
        Polianka.Core.Indexes.ready?()
      catch
        _, _ -> false
      end
    end)
  end)

warm =
  Task.async(fn -> poll.(poll, fn -> match?(%{finished_at: f} when f != nil, Polianka.Topic.Warmer.state()) end) end)

[page, list, th, warm] = Task.await_many([page, list, th, warm], :infinity)
Enum.each(loaders, &Process.exit(&1, :kill))

lr =
  try do
    Polianka.Core.Indexes.ready?()
  catch
    _, _ -> nil
  end

ws = Polianka.Topic.Warmer.state()

IO.puts(
  "cold-start app=#{app} store=#{store} topic_page=#{inspect(page)} topic_list=#{inspect(list)} " <>
    "indexes_ready=#{inspect(th)} all_topics=#{inspect(warm)} indexes=#{inspect(lr)} warm=#{ws && "#{ws.done}/#{ws.total}"} load=#{load} topic=#{tid}"
)

System.halt(0)
