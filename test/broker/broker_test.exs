defmodule Polianka.BrokerTest do
  use ExUnit.Case, async: true
  alias Polianka.Broker

  @moduletag :tmp_dir

  defp start(ctx, opts \\ []) do
    me = self()
    name = :"broker_#{System.unique_integer([:positive])}"

    base = [
      name: name,
      data_dir: Path.join(ctx.tmp_dir, "data"),
      writable_roots: [ctx.tmp_dir],
      deliver: fn s, r -> send(me, {:delivered, s, r}) end
    ]

    {:ok, pid} = Broker.start_link(Keyword.merge(base, opts))
    on_exit(fn -> if Process.alive?(pid), do: Process.exit(pid, :kill) end)
    name
  end

  defp work(ctx) do
    w = Path.join(ctx.tmp_dir, "work")
    File.mkdir_p!(w)
    w
  end

  test "card text is exact", ctx do
    b = start(ctx)
    w = work(ctx)

    req = %{
      argv: ["git", "push", "origin", "it's main"],
      cwd: w,
      class: "publish",
      paths: [w],
      reason: "ship fix"
    }

    assert {:ask, spec} = Broker.request(b, "s1", req)
    assert spec["irreversible_class"] == "publish"
    assert spec["takeaway"] == "Run `git push origin 'it'\"'\"'s main'`?"

    assert spec["body"] ==
             """
             Runs once, outside the session sandbox:

                 $ git push origin 'it'"'"'s main'

             cwd: #{w}
             paths (writable):
               - #{w}

             Why: ship fix\
             """

    assert File.exists?(Path.join([ctx.tmp_dir, "data", "broker", spec["id"] <> ".json"]))
  end

  test "validation", ctx do
    b = start(ctx)
    w = work(ctx)
    assert {:error, _} = Broker.request(b, "s", %{argv: [], cwd: w, class: "publish"})
    assert {:error, _} = Broker.request(b, "s", %{argv: ["x"], cwd: "rel", class: "publish"})
    assert {:error, _} = Broker.request(b, "s", %{argv: ["x"], cwd: "/usr", class: "publish"})
    assert {:error, _} = Broker.request(b, "s", %{argv: ["x"], cwd: w, class: "nope"})

    assert {:error, _} =
             Broker.request(b, "s", %{argv: ["x"], cwd: w, class: "jobs", paths: ["rel"]})
  end

  test "data_delete with an rm target outside paths is refused", ctx do
    b = start(ctx)
    w = work(ctx)
    d = Path.join(w, "d")

    assert {:error, msg} =
             Broker.request(b, "s", %{
               argv: ["rm", "-f", "--", "#{d}/a", "../other"],
               cwd: d,
               class: "data_delete",
               paths: [d]
             })

    assert msg =~ "../other"

    assert {:ask, _} =
             Broker.request(b, "s", %{
               argv: ["rm", "-rf", "a"],
               cwd: d,
               class: "data_delete",
               paths: [d]
             })
  end

  test "standing grant short-circuits and runs", ctx do
    w = work(ctx)

    b =
      start(ctx,
        grants: fn "s" -> [%{class: "publish"}, %{class: "jobs", pattern: "sbatch *"}] end
      )

    assert {:run, id} = Broker.request(b, "s", %{argv: ["true"], cwd: w, class: "publish"})
    assert_receive {:delivered, "s", %{id: ^id, exit: 0}}, 5000
    # no-pattern grant covers only publish
    assert {:ask, _} = Broker.request(b, "s", %{argv: ["true"], cwd: w, class: "jobs"})
    assert {:run, _} = Broker.request(b, "s", %{argv: ["sbatch", "x"], cwd: w, class: "jobs"})
  end

  test "approve twice runs once; deny never runs", ctx do
    b = start(ctx)
    w = work(ctx)
    log = Path.join(w, "log")

    {:ask, %{"id" => id}} =
      Broker.request(b, "s", %{
        argv: ["sh", "-c", "echo x >> log; echo hi"],
        cwd: w,
        class: "jobs"
      })

    assert {:ok, :running} = Broker.approve(b, id)
    assert_receive {:delivered, "s", %{id: ^id, exit: 0, output_tail: "hi\n"}}, 5000
    assert {:ok, %{exit: 0, state: "done"}} = Broker.approve(b, id)
    refute_receive {:delivered, _, _}, 300
    assert File.read!(log) == "x\n"

    {:ask, %{"id" => id2}} =
      Broker.request(b, "s", %{argv: ["sh", "-c", "echo y >> log"], cwd: w, class: "jobs"})

    assert :ok = Broker.deny(b, id2)
    assert {:error, :denied} = Broker.approve(b, id2)
    refute_receive {:delivered, _, _}, 300
    assert File.read!(log) == "x\n"
  end

  test "bwrap confinement: listed file deletable, sibling not", ctx do
    b = start(ctx)
    w = work(ctx)
    d = Path.join(ctx.tmp_dir, "data_area")
    File.mkdir_p!(d)
    keep = Path.join(d, "keep")
    gone = Path.join(d, "gone")
    File.write!(keep, "k")
    File.write!(gone, "g")

    {:ask, %{"id" => id}} =
      Broker.request(b, "s", %{argv: ["rm", gone], cwd: w, class: "data_delete", paths: [gone]})

    Broker.approve(b, id)
    assert_receive {:delivered, _, %{id: ^id, exit: 0}}, 5000
    refute File.exists?(gone)

    File.write!(gone, "g")

    {:ask, %{"id" => id}} =
      Broker.request(b, "s", %{
        argv: ["sh", "-c", "rm -f #{keep}; rm #{gone}"],
        cwd: w,
        class: "jobs",
        paths: [gone]
      })

    Broker.approve(b, id)
    assert_receive {:delivered, _, %{id: ^id, exit: 0, output_tail: out}}, 5000
    assert out =~ "rm"
    assert File.exists?(keep)
    refute File.exists?(gone)
  end

  test "timeout kills the process group", ctx do
    b = start(ctx, timeout_ms: 700)
    w = work(ctx)
    pidf = Path.join(w, "pid")

    {:ask, %{"id" => id}} =
      Broker.request(b, "s", %{
        argv: ["sh", "-c", "sleep 60 & echo $! > #{pidf}; wait"],
        cwd: w,
        class: "jobs"
      })

    Broker.approve(b, id)
    assert_receive {:delivered, _, %{id: ^id, exit: nil, output_tail: out}}, 10_000
    assert out =~ "timed out"
    pid = pidf |> File.read!() |> String.trim()
    Process.sleep(300)
    refute File.exists?("/proc/#{pid}") and not (File.read!("/proc/#{pid}/stat") =~ ") Z ")
  end

  test "restart mid-run: reported unknown, not re-run", ctx do
    w = work(ctx)
    log = Path.join(w, "log")
    dir = Path.join([ctx.tmp_dir, "data", "broker"])
    File.mkdir_p!(dir)

    rec = %{
      "id" => "brX",
      "session" => "s",
      "state" => "started",
      "argv" => ["sh", "-c", "echo x >> #{log}"],
      "cwd" => w,
      "class" => "jobs",
      "paths" => [],
      "reason" => ""
    }

    File.write!(Path.join(dir, "brX.json"), JSON.encode!(rec))
    b = start(ctx)

    assert_receive {:delivered, "s",
                    %{id: "brX", exit: nil, output_tail: "state unknown, not re-run"}},
                   2000

    assert {:ok, %{state: "unknown"}} = Broker.approve(b, "brX")
    refute File.exists?(log)
    assert JSON.decode!(File.read!(Path.join(dir, "brX.json")))["state"] == "unknown"
  end
end
