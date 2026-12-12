defmodule Polianka.BlobsDeriveTest do
  use ExUnit.Case, async: false

  alias Polianka.{Blobs, EventStore}
  alias Polianka.Blobs.Derive
  alias Polianka.Blobs.Derive.Stream
  alias Polianka.Tools.Attachments

  describe "the stream recipe" do
    test "is the agents' recipe with the two paths put in and no leftovers" do
      args = Stream.args("/tmp/src.mp4", "/tmp/dst.mp4")

      assert Enum.take(args, 4) == ["-y", "-nostdin", "-v", "error"]
      assert "-force_key_frames" in args and "-movflags" in args and "+faststart" in args
      refute "-g" in args
      assert "/tmp/src.mp4" in args and List.last(args) == "/tmp/dst.mp4"
      refute "in.mp4" in args or "out.mp4" in args
      refute "ffmpeg" in args
      assert Attachments.video_recipe() =~ "-force_key_frames"
    end

    test "the scale filter stays one argument and the keyframe expression too" do
      args = Stream.args("a", "b")
      [vf] = for {"-vf", i} <- Enum.with_index(args), do: Enum.at(args, i + 1)
      assert vf =~ "scale=" and vf =~ "fps=30"
      assert "expr:gte(t,n_forced*2)" in args
    end
  end

  describe "light clips" do
    test "light?/3 needs a low bit rate and a size inside the 1280x720 box" do
      assert Stream.light?(1280, 720, 2_000_000)
      assert Stream.light?(720, 1280, 2_999_999)
      assert Stream.light?(406, 720, 500_000)
      refute Stream.light?(1280, 720, 3_000_000)
      refute Stream.light?(1920, 1080, 1_000_000)
      refute Stream.light?(1200, 1200, 1_000_000)
      refute Stream.light?(1280, 720, nil)
      refute Stream.light?(nil, 720, 100)
    end

    test "moov_first?/1 looks at the order of the boxes in the head" do
      assert Stream.moov_first?("....ftypisom....moov....mdat....")
      refute Stream.moov_first?("....ftypisom....mdat....moov....")
      assert Stream.moov_first?("....ftypisom....moov....")
      refute Stream.moov_first?("....ftypisom....mdat....")
      refute Stream.moov_first?("")
    end
  end

  describe "on a real clip" do
    @describetag timeout: 240_000

    setup do
      dir = PoliankaWeb.Fixtures.tmp_dir!("pe_derive")
      name = :derive_test_store

      start_supervised!(
        {EventStore, path: Path.join(dir, "core.db"), name: name, segment_ms: :off, disk_ms: :off, backup_hour: :off}
      )

      on_exit(fn -> File.rm_rf(dir) end)
      have = System.find_executable("ffmpeg") && System.find_executable("ffprobe")
      %{store: name, dir: dir, skip: !have}
    end

    defp clip(dir, name, args) do
      path = Path.join(dir, name)
      gen = ~w(-y -loglevel error -f lavfi -i) ++ args ++ ["-pix_fmt", "yuv420p", path]
      {_, 0} = System.cmd("ffmpeg", gen, env: [], stderr_to_stdout: true)
      path
    end

    defp probe(path, entries) do
      args = ~w(-v error -select_streams v:0 -show_entries) ++ [entries, "-of", "default=nw=1", path]
      {out, 0} = System.cmd("ffprobe", args, env: [])
      out
    end

    test "a heavy clip gets a smaller 720p stream with the index up front", %{store: s, dir: dir, skip: skip} do
      if skip do
        :ok
      else
        # moov at the end (no faststart), 1080p, high rate: exactly what the agents' big clips look like
        src = clip(dir, "big.mp4", ~w(testsrc2=size=1920x1080:rate=30:duration=8 -c:v libx264 -b:v 20M))
        {:ok, sha} = Blobs.put(File.read!(src), store: s, mime: "video/mp4")

        assert {:ok, path, "video/mp4"} = Derive.get(sha, "stream", "video/mp4", store: s)
        assert File.stat!(path).size < File.stat!(src).size
        assert {_, _} = :binary.match(binary_part(File.read!(path), 0, 65_536), "moov")

        out = probe(path, "stream=codec_name,pix_fmt,width,height")
        assert out =~ "codec_name=h264" and out =~ "pix_fmt=yuv420p"
        [_, h] = Regex.run(~r/height=(\d+)/, out)
        assert String.to_integer(h) <= 720

        refute File.exists?(path <> ".light") or File.exists?(path <> ".fail")
        assert {:ok, ^path, "video/mp4"} = Derive.get(sha, "stream", "video/mp4", store: s)
      end
    end

    test "a clip that is already light is served as it is: a marker, no stream", %{store: s, dir: dir, skip: skip} do
      if skip do
        :ok
      else
        light = ~w(testsrc2=size=640x360:rate=24:duration=3 -c:v libx264 -b:v 400k -movflags +faststart)
        src = clip(dir, "small.mp4", light)

        {:ok, sha} = Blobs.put(File.read!(src), store: s, mime: "video/mp4")

        assert :error = Derive.get(sha, "stream", "video/mp4", store: s)
        {:ok, bdir} = Blobs.blobs_dir(store: s)
        out = Path.join([Derive.derived_dir(bdir), binary_part(sha, 0, 2), sha <> ".stream"])
        assert File.exists?(out <> ".light")
        refute File.exists?(out)
        assert :error = Derive.get(sha, "stream", "video/mp4", store: s)
        assert Derive.cached?(sha, "stream", store: s)
      end
    end
  end

  test "stream applies to videos only" do
    assert Derive.applies?("stream", "video/mp4")
    refute Derive.applies?("stream", "image/png")
    assert "stream" in Derive.kinds()
  end
end
