defmodule PoliankaWeb.BlobControllerTest do
  use ExUnit.Case, async: false
  alias Polianka.{Blobs, EventStore}

  setup do
    dir = Path.join(System.tmp_dir!(), "pe_blob_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    name = :blob_test_store
    start_supervised!({EventStore, path: Path.join(dir, "core.db"), name: name, segment_ms: :off, disk_ms: :off, backup_hour: :off})
    Application.put_env(:polianka, :blob_store, name)
    on_exit(fn -> Application.delete_env(:polianka, :blob_store); File.rm_rf(dir) end)
    %{store: name}
  end

  defp get(path, session \\ %{"user" => "lili"}) do
    Plug.Test.conn(:get, path) |> Plug.Test.init_test_session(session) |> PoliankaWeb.Router.call(PoliankaWeb.Router.init([]))
  end

  test "serves blob bytes with their mime, needs a login, derivatives fall back to the image", %{store: s} do
    png = <<137, 80, 78, 71, 13, 10, 26, 10, "fake">>
    {:ok, sha} = Blobs.put(png, store: s, mime: "image/png")
    {:ok, csv} = Blobs.put("a,b\n1,2\n", store: s, mime: "text/csv")

    c = get("/blob/" <> sha)
    assert c.status == 200 and c.resp_body == png
    assert ["image/png" <> _] = Plug.Conn.get_resp_header(c, "content-type")

    c = get("/blob/#{sha}/d/thumb480")
    assert c.status == 302 and Plug.Conn.get_resp_header(c, "location") == ["/blob/" <> sha]

    c = get("/blob/" <> csv)
    assert c.status == 200
    assert [_] = Plug.Conn.get_resp_header(c, "content-disposition")
    assert get("/blob/#{csv}/d/thumb480").status == 404

    assert get("/blob/" <> String.duplicate("0", 64)).status == 404
    assert get("/blob/..%2Fetc").status == 404
    assert get("/blob/" <> sha, %{}).status == 302
  end
end
