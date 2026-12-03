defmodule Polianka.Broker.UploadClassTest do
  # G15: uploads are their own irreversible class (TS guards GuardClass "upload")
  use ExUnit.Case, async: true
  alias Polianka.Broker
  alias Polianka.Broker.Glue

  @moduletag :tmp_dir

  defp start(ctx, opts \\ []) do
    name = :"broker_up_#{System.unique_integer([:positive])}"

    base = [
      name: name,
      data_dir: Path.join(ctx.tmp_dir, "data"),
      writable_roots: [ctx.tmp_dir],
      deliver: fn _, _ -> :ok end
    ]

    {:ok, pid} = Broker.start_link(Keyword.merge(base, opts))
    on_exit(fn -> if Process.alive?(pid), do: Process.exit(pid, :kill) end)
    name
  end

  test "upload_dest finds the remote host" do
    assert Broker.upload_dest(["scp", "-r", "out/", "me@cluster.example.org:/data/x"]) == "cluster.example.org"
    assert Broker.upload_dest(["rsync", "-a", "out", "store:/x"]) == "store"
    assert Broker.upload_dest(["curl", "-T", "f.bin", "https://up.example.com/a"]) == "https://up.example.com"
    assert Broker.upload_dest(["aws", "s3", "cp", "f", "s3://bucket/k"]) == "s3://bucket"
    assert Broker.upload_dest(["hf", "upload", "me/model", "./ckpt"]) == "huggingface.co/me/model"
    assert Broker.upload_dest(["cp", "a", "b"]) == nil
  end

  test "an upload asks with irreversible_class upload; a copy without a remote destination is a plain command", ctx do
    b = start(ctx)

    assert {:ask, spec} =
             Broker.request(b, "s", %{argv: ["scp", "f", "h.example:/x"], cwd: ctx.tmp_dir, class: "upload"})

    assert spec["irreversible_class"] == "upload"
    assert {:ask, spec} = Broker.request(b, "s", %{argv: ["cp", "a", "b"], cwd: ctx.tmp_dir, class: "upload"})
    assert spec["irreversible_class"] == "jobs"
  end

  test "a topic24 upload grant is keyed by host and covers that host only", ctx do
    b = start(ctx, grants: fn "s" -> [%{class: "upload", pattern: "h.example"}] end)

    assert {:run, _} =
             Broker.request(b, "s", %{
               argv: ["scp", "-o", "ConnectTimeout=1", "f", "h.example:/x"],
               cwd: ctx.tmp_dir,
               class: "upload"
             })

    assert {:ask, _} =
             Broker.request(b, "s", %{argv: ["scp", "f", "other.example:/x"], cwd: ctx.tmp_dir, class: "upload"})

    # B1: the grant covers a transfer tool to that host, not any argv that mentions it
    assert {:ask, _} = Broker.request(b, "s", %{argv: ["true", "h.example:/x"], cwd: ctx.tmp_dir, class: "upload"})
    assert Broker.grant_key(%{"class" => "upload", "argv" => ["scp", "f", "u@h.example:/x"]}) == "h.example"
  end

  test "glue passes upload grants through" do
    assert [%{class: "upload", pattern: "h"}] = Glue.broker_grants([%{"class" => "upload", "pattern" => "h"}], "s")
  end
end
