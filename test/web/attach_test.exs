defmodule PoliankaWeb.AttachTest do
  use ExUnit.Case, async: false
  alias PoliankaWeb.{Fixtures, Uploads, UploadController}
  alias Polianka.{Blobs, Topic}

  setup_all do
    Fixtures.start_core()
    :ok
  end

  setup do
    d = Fixtures.tmp_dir!("pe_att")
    Polianka.Config.put_test(:upload_dir, d)
    Polianka.Config.put_test(:test_blob_store, Fixtures.store())

    on_exit(fn ->
      Polianka.Config.delete_test(:upload_dir)
      Polianka.Config.delete_test(:test_blob_store)
      File.rm_rf(d)
    end)

    {:ok, Fixtures.seed_topic()}
  end

  defp sha(b), do: :crypto.hash(:sha256, b) |> Base.encode16(case: :lower)

  defp post(params) do
    Plug.Test.conn(:post, "/api/uploads", params) |> UploadController.call(:create)
  end

  defp patch(uid, off, body) do
    Plug.Test.conn(:patch, "/api/uploads/#{uid}", body)
    |> Plug.Conn.put_req_header("upload-offset", to_string(off))
    |> Map.put(:path_params, %{"uid" => uid})
    |> Map.put(:params, %{"uid" => uid})
    |> UploadController.call(:chunk)
  end

  defp j(c), do: JSON.decode!(c.resp_body)

  test "resumable upload: offer, chunks, wrong offset 409, sha verified, then complete" do
    data = :crypto.strong_rand_bytes(5000) <> "tail-#{System.unique_integer()}"
    h = sha(data)
    c = post(%{"sha256" => h, "bytes" => byte_size(data), "mime" => "text/csv", "name" => "x.csv"})
    assert c.status == 200 and j(c) == %{"upload_id" => h, "offset" => 0}

    <<a::binary-size(3000), b::binary>> = data
    c = patch(h, 0, a)
    assert c.status == 200 and j(c) == %{"offset" => 3000, "complete" => false}
    c = patch(h, 10, b)
    assert c.status == 409 and j(c) == %{"offset" => 3000}
    # an interrupted client re-offers and resumes from the hub's offset
    assert j(post(%{"sha256" => h, "bytes" => byte_size(data)}))["offset"] == 3000
    c = patch(h, 3000, b)
    assert c.status == 200 and j(c)["complete"] == true

    assert {:ok, ^data} = Blobs.get(h, store: Fixtures.store())
    assert Uploads.row(h)["mime"] == "text/csv"
    assert Uploads.name(h) == "x.csv"
    # already on the hub: the offer says "all of it"
    assert j(post(%{"sha256" => h, "bytes" => byte_size(data)}))["offset"] == byte_size(data)
  end

  test "B141: a multi-megabyte upload is stored through the streaming blob writer and reads back identical" do
    data = :crypto.strong_rand_bytes(2_500_000)
    h = sha(data)
    assert post(%{"sha256" => h, "bytes" => byte_size(data), "mime" => "application/octet-stream"}).status == 200
    c = patch(h, 0, data)
    assert c.status == 200 and j(c)["complete"] == true
    assert {:ok, ^data} = Blobs.get(h, store: Fixtures.store())
    assert Uploads.row(h)["bytes"] == byte_size(data)
    # no temp file is left behind in the blob store
    {:ok, dir} = Blobs.blobs_dir(store: Fixtures.store())
    assert Path.wildcard(Path.join([dir, ".incoming", "#{h}.*"])) == []
  end

  test "B142: a CSV uploaded with a generic mime is still read as a table through its file name" do
    data = "a,b\n1,2\n3,4\n#{System.unique_integer()}\n"
    h = sha(data)
    mime = "application/octet-stream"
    assert post(%{"sha256" => h, "bytes" => byte_size(data), "mime" => mime, "name" => "data.csv"}).status == 200
    assert patch(h, 0, data).status == 200

    assert {:ok, %{columns: [%{"name" => "a"}, %{"name" => "b"}], name: "data.csv"}} =
             PoliankaWeb.TableController.load(h)

    other = "a,b\n9,9\n#{System.unique_integer()}\n"
    h2 = sha(other)
    assert post(%{"sha256" => h2, "bytes" => byte_size(other), "mime" => mime, "name" => "notes.bin"}).status == 200
    assert patch(h2, 0, other).status == 200
    assert PoliankaWeb.TableController.load(h2) == :error
  end

  test "B141: a part file that cannot be read leaves no temp blob behind" do
    {:ok, w} = Blobs.open_stream(String.duplicate("c", 64), store: Fixtures.store())
    assert {:error, %File.Error{}} = Uploads.copy_part("/nonexistent/part-file", w)
    refute File.exists?(w.tmp)
  end

  test "bad args, too large, hash mismatch" do
    assert post(%{"sha256" => "nope", "bytes" => 3}).status == 400
    assert post(%{"sha256" => String.duplicate("a", 64), "bytes" => 0}).status == 400
    assert post(%{"sha256" => String.duplicate("a", 64), "bytes" => Uploads.max_bytes() + 1}).status == 413
    h = String.duplicate("b", 64)
    assert post(%{"sha256" => h, "bytes" => 3}).status == 200
    c = patch(h, 0, "abc")
    assert c.status == 400 and j(c)["error"] =~ "hash_mismatch"
    refute Uploads.complete?(h)
    assert patch(h, "x", "abc").status == 400
  end

  test "send puts rpc.images and args.files in the command like the TS hub", c do
    png = <<137, 80, 78, 71, 13, 10, 26, 10>> <> "img-#{System.unique_integer()}"
    {:ok, ih} = Blobs.put(png, mime: "image/png", store: Fixtures.store())
    {:ok, fh} = Blobs.put("a,b\n#{System.unique_integer()}\n", mime: "text/csv", store: Fixtures.store())
    missing = String.duplicate("c", 64)
    p = %{"images" => [ih, missing], "files" => [fh], "names" => %{fh => "data.csv"}}

    assert {:ok, id} = Uploads.send(c.child, "look", p, idem_key: "att-#{System.unique_integer([:positive])}")
    {:ok, cmd} = Topic.get_command(c.topic, id)
    assert cmd["op"] == "rpc" and cmd["via"] == "web"
    rpc = cmd["args"]["rpc"]
    assert rpc["type"] == "prompt" and rpc["message"] == "look" and rpc["streamingBehavior"] == "steer"
    assert rpc["images"] == [%{"type" => "image", "data" => Base.encode64(png), "mimeType" => "image/png"}]
    [f] = cmd["args"]["files"]
    assert f["sha256"] == fh and f["name"] == "data.csv" and f["mime"] == "text/csv" and is_integer(f["bytes"])

    # attachments alone are a message; incomplete ones alone are not
    assert {:ok, _} = Uploads.send(c.child, "", %{"images" => [ih]})
    assert {:error, :empty_message} = Uploads.send(c.child, " ", %{"files" => [missing]})
    assert Uploads.any?(%{"files" => [missing]}) and not Uploads.any?(%{"text" => "x"})
  end

  test "a sent image and PDF ride with the message as attachments, the PDF named in the reminder with its path", c do
    png = <<137, 80, 78, 71, 13, 10, 26, 10>> <> "img-#{System.unique_integer()}"
    pdf = "%PDF-1.4\n%#{System.unique_integer()}\n%%EOF\n"
    {:ok, ih} = Blobs.put(png, mime: "image/png", store: Fixtures.store())
    {:ok, ph} = Blobs.put(pdf, mime: "application/pdf", store: Fixtures.store())
    p = %{"images" => [ih], "files" => [ph], "names" => %{ih => "shot.png", ph => "paper.pdf"}}

    assert [
             %{"sha256" => ^ih, "name" => "shot.png", "mime" => "image/png", "bytes" => ib},
             %{"sha256" => ^ph, "name" => "paper.pdf", "mime" => "application/pdf", "bytes" => pb}
           ] = Uploads.attachments(p)

    assert ib == byte_size(png) and pb == byte_size(pdf)

    assert {:ok, id} = Uploads.send(c.child, "read this", p, idem_key: "att-#{System.unique_integer([:positive])}")
    {:ok, cmd} = Topic.get_command(c.topic, id)
    rpc = cmd["args"]["rpc"]
    assert [%{"name" => "shot.png"}, %{"name" => "paper.pdf"}] = rpc["attachments"]
    # only the non-image file is named in the reminder (jcode gets the image inline), with a plain copy on disk
    assert rpc["reminder"] =~ "paper.pdf (#{byte_size(pdf)} B, application/pdf): /"
    refute rpc["reminder"] =~ "shot.png"
    [path] = Regex.run(~r{: (/\S+)$}m, rpc["reminder"], capture: :all_but_first)
    assert File.read!(path) == pdf

    # images only: no reminder
    assert Uploads.files_reminder(Uploads.attachments(%{"images" => [ih]})) == nil
  end
end
