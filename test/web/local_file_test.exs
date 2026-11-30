defmodule PoliankaWeb.LocalFileTest do
  # a text attachment posted without bytes (legacy studio posts) reads from the file its node attached, and nothing else
  use ExUnit.Case, async: false
  import Phoenix.LiveViewTest, only: [render_component: 2]
  alias PoliankaWeb.{Fixtures, LocalFile}
  alias PoliankaWeb.ReportLive.Components

  @moduletag :tmp_dir

  defp get(path, session \\ %{"user" => "lili"}) do
    Plug.Test.conn(:get, path)
    |> Plug.Test.init_test_session(session)
    |> PoliankaWeb.Router.call(PoliankaWeb.Router.init([]))
  end

  setup %{tmp_dir: dir} do
    Fixtures.start_core()
    ids = Fixtures.seed_topic(transcript: 0)
    u = System.unique_integer([:positive])
    pid = "p_local#{u}"

    # the stored path names the session by id, but the file sits in the folder named after the session
    stored = Path.join([dir, "dev", "sessions", ids.child, "studio", "outline", "v1.md"])
    real = Path.join([dir, "dev", "sessions", "worker", "studio", "outline", "v1.md"])
    File.mkdir_p!(Path.dirname(real))
    File.write!(real, "# Outline\n\nlegacy body\n")

    binary = Path.join([dir, "dev", "sessions", "worker", "frame.bin"])
    File.write!(binary, <<0, 1, 2, 255>>)

    secret = Path.join(dir, "secret.md")
    File.write!(secret, "not attached\n")

    evs = [
      Fixtures.ev(ids.child, "post.created", %{
        "id" => pid,
        "node" => ids.child,
        "takeaway" => "outline v1",
        "text" => "",
        "level" => "fyi",
        "attachments" => [
          %{"local_path" => stored, "kind" => "file", "name" => "v1.md"},
          %{"local_path" => binary, "kind" => "file", "name" => "frame.bin"}
        ]
      })
    ]

    {:ok, _} = Polianka.EventStore.append(Fixtures.store(), ids.topic, evs, 5_000)

    {:ok, child: ids.child, stored: stored, real: real, binary: binary, secret: secret, post: pid}
  end

  defp q(path, name), do: URI.encode_query(%{"path" => path, "name" => name})

  test "a candidate is the stored path, then the same path in the folder named after the session", %{
    child: child,
    stored: stored,
    real: real
  } do
    assert LocalFile.candidates(stored, nil, child, "worker") == [stored, real]

    assert LocalFile.candidates("dev/sessions/#{child}/x.md", "/repo", child, "worker") == [
             "/repo/dev/sessions/#{child}/x.md",
             "/repo/dev/sessions/worker/x.md"
           ]
  end

  test "the endpoint serves the markdown the node attached, rendered as text", %{child: child, stored: stored} do
    conn = get("/frag/local/#{child}?" <> q(stored, "v1.md"))
    assert conn.status == 200
    assert conn.resp_body =~ "legacy body"
  end

  test "a file the node did not attach is not served", %{child: child, secret: secret} do
    assert get("/frag/local/#{child}?" <> q(secret, "secret.md")).status == 404
  end

  test "a binary attachment is not served as text", %{child: child, binary: binary} do
    assert get("/frag/local/#{child}?" <> q(binary, "frame.bin")).status == 404
  end

  test "an unknown node gets no file", %{stored: stored} do
    assert get("/frag/local/s_nobody?" <> q(stored, "v1.md")).status == 404
  end

  test "the report card opens a legacy markdown attachment from its node, with no blob link", %{
    child: child,
    stored: stored
  } do
    html =
      render_component(&Components.doc/1,
        a: %{"kind" => "file", "name" => "v1.md", "local_path" => stored, "node" => child},
        key: "k"
      )

    assert html =~ ~s(data-src="/frag/local/#{child}?)
    refute html =~ "/blob/"
    refute html =~ "not uploaded"
  end
end
