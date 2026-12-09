defmodule Polianka.Latency.ToolUnderRenderTest do
  @moduledoc """
  Load test of the tool path: hub tool calls (hub_status, hub_post, hub_send,
  hub_access_request, hub_approve) go through the real dispatcher into a real `Topic.Server` while

    * an `ExportView` renders big topics back to back (a 20 ms debounce, every render rewrites ~60 files),
    * the BEAM's single `file_server_2` is saturated by hammer processes (stands in for a slow shared file system:
      a plain `File.*` call queues behind them), and
    * CPU burner processes compete for the schedulers.

  The p95 of every tool must stay under `LOAD_P95_MS` (default 1000 ms). Scale it up with `LOAD_ITERS`,
  `LOAD_HAMMERS` and `LOAD_BURNERS`; `LOAD_OUT` appends the numbers as one JSON line to a file.
  Not async: it owns the global topic runtime and loads the whole VM.
  """
  use ExUnit.Case, async: false
  @moduletag :capture_log
  @moduletag :tmp_dir
  @moduletag timeout: 300_000

  alias Polianka.Test.ToolHost

  setup do: ToolHost.lili_starts()

  @topic "tp_load"
  @root "s_root"

  setup %{tmp_dir: dir} do
    ToolHost.boot(dir)
    folder = Path.join(dir, "repo")
    File.mkdir_p!(folder)
    ToolHost.topic(@topic, @root, name: "load", host: "ws1", folder: folder)
    %{dir: dir, folder: folder}
  end

  defp env(k, d), do: String.to_integer(System.get_env(k, to_string(d)))

  # 50 sessions with a report each, 1 500 ledger entries: every render rewrites ~55 files (the content carries the
  # render counter) so the file work never short-circuits on "unchanged"
  defp heavy_rows(_topic, table) do
    n = System.unique_integer([:positive])

    rows =
      case table do
        "topics" -> [%{"id" => @topic, "name" => "load"}]
        "sessions" -> for i <- 1..50, do: %{"id" => "s#{i}", "name" => "w#{i}"}
        "reports" -> for i <- 1..50, do: %{"session" => "s#{i}", "title" => "Report #{i} #{n}"}
        "ledger_entries" -> for i <- 1..1_500, do: %{"id" => "l#{i}", "type" => "fact", "text" => "entry #{i} #{n}"}
        _ -> []
      end

    {:ok, rows}
  end

  defp pct(xs, p) do
    s = Enum.sort(xs)
    Enum.at(s, min(length(s) - 1, trunc(Float.ceil(p / 100 * length(s))) - 1))
  end

  defp timed(f) do
    {us, r} = :timer.tc(f)
    {us / 1000, r}
  end

  test "tool calls stay under 1 s at p95 while renders run on a saturated file server", %{dir: dir, folder: folder} do
    iters = env("LOAD_ITERS", 25)
    hammers = env("LOAD_HAMMERS", 96)
    burners = env("LOAD_BURNERS", 8)
    p95_limit = env("LOAD_P95_MS", 1_000)

    call = fn n, tool, args, from -> ToolHost.call(@topic, n, tool, args, from) end
    assert call.(1, "hub_spawn", %{"task" => "x", "name" => "kid", "preset" => "build"}, @root)["ok"]
    kid = "s_" <> String.downcase(ToolHost.req(1))

    # the render side: appends from the tool calls below trigger renders through the real events channel
    ev_dir = Path.join(dir, "export")

    start_supervised!(
      {Polianka.ExportView, name: :load_ev, dir: ev_dir, debounce_ms: 20, rows: &heavy_rows/2, subscribe: true}
    )

    # file server saturation + CPU load
    stop = :atomics.new(1, [])
    hammer_path = Path.join(dir, "hammer")
    File.mkdir_p!(hammer_path)

    loop = fn loop, f ->
      if :atomics.get(stop, 1) == 0 do
        f.()
        loop.(loop, f)
      end
    end

    # appends of the tool calls arrive on the real events channel in production; the pump stands in for them
    ev = Process.whereis(:load_ev)

    spawn(fn ->
      loop.(loop, fn ->
        send(ev, {:render, @topic})
        Process.sleep(25)
      end)
    end)

    for _ <- 1..hammers, do: spawn(fn -> loop.(loop, fn -> File.stat(hammer_path) end) end)
    for _ <- 1..burners, do: spawn(fn -> loop.(loop, fn -> Enum.reduce(1..20_000, 0, &(&1 + &2)) end) end)
    on_exit(fn -> :atomics.put(stop, 1, 1) end)
    Process.sleep(200)

    # what the hammers do to a plain File call (the old tool path and render path used these)
    {file_ms, _} = timed(fn -> for _ <- 1..20, do: File.stat(hammer_path) end)
    {fs_ms, _} = timed(fn -> for _ <- 1..20, do: Polianka.Fs.type(hammer_path) end)

    lat =
      for i <- 1..iters, reduce: %{} do
        acc ->
          n = 100 + i * 10

          steps = [
            {"hub_status", fn -> call.(n, "hub_status", %{"status_detail" => "step #{i}"}, kid) end},
            {"hub_post", fn -> call.(n + 2, "hub_post", %{"takeaway" => "finding #{i}"}, kid) end},
            {"hub_send", fn -> call.(n + 3, "hub_send", %{"to" => "kid", "text" => "ping #{i}"}, @root) end},
            {"hub_access_request",
             fn ->
               call.(
                 n + 4,
                 "hub_access_request",
                 %{"add" => %{"write" => [Path.join(folder, "w#{i}/**")]}, "why" => "w#{i}"},
                 kid
               )
             end},
            {"hub_access_request_pace",
             fn ->
               call.(
                 n + 6,
                 "hub_access_request",
                 %{"add" => %{"pace" => if(rem(i, 2) == 0, do: "solo", else: "together")}, "why" => "p#{i}"},
                 kid
               )
             end}
          ]

          {acc, ask} =
            Enum.reduce(steps, {acc, nil}, fn {name, f}, {acc, ask} ->
              {ms, r} = timed(f)
              assert r["ok"], inspect(r)

              ask =
                if name == "hub_access_request_pace",
                  do: r["details"]["ask"] || with([id | _] <- Regex.run(~r/a_[0-9a-z]+/i, r["text"]), do: id),
                  else: ask

              {Map.update(acc, name, [ms], &[ms | &1]), ask}
            end)

          if ask do
            {ms, r} = timed(fn -> call.(n + 5, "hub_approve", %{"ask" => ask, "option" => "allow"}, @root) end)
            assert r["ok"], inspect(r)
            Map.update(acc, "hub_approve", [ms], &[ms | &1])
          else
            acc
          end
      end

    :atomics.put(stop, 1, 1)
    info = Polianka.ExportView.info(:load_ev)

    table =
      for {tool, xs} <- Enum.sort(lat), into: %{} do
        {tool, %{n: length(xs), p50: pct(xs, 50), p95: pct(xs, 95), max: Enum.max(xs)}}
      end

    line = %{
      at: DateTime.utc_now() |> DateTime.to_iso8601(),
      iters: iters,
      hammers: hammers,
      burners: burners,
      file_stat_ms_per_20: file_ms,
      fs_type_ms_per_20: fs_ms,
      export_files: length(Path.wildcard(Path.join(ev_dir, "**/*.md"))),
      export_state: Map.new(info, fn {k, v} -> {k, inspect(v)} end),
      tools_ms: table
    }

    IO.puts("\nLOAD #{JSON.encode!(line)}")

    with out when is_binary(out) <- System.get_env("LOAD_OUT"),
         do: File.write!(out, JSON.encode!(line) <> "\n", [:append])

    assert Map.has_key?(table, "hub_approve"), "no approve ran"
    assert line.export_files > 0, "no render ran during the load"
    for {tool, %{p95: p95}} <- table, do: assert(p95 < p95_limit, "#{tool} p95 #{round(p95)} ms >= #{p95_limit} ms")
  end
end
