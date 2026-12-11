defmodule Polianka.Tools.AttachmentsTest do
  use ExUnit.Case, async: true

  alias Polianka.Tools.Attachments

  @moduletag :tmp_dir

  @mb 1_048_576

  defp sparse(path, bytes) do
    {:ok, f} = :file.open(path, [:write, :raw, :binary])
    {:ok, _} = :file.position(f, bytes)
    :ok = :file.truncate(f)
    :ok = :file.close(f)
    path
  end

  defp prepare(path, extra \\ %{}) do
    me = self()

    put = fn b ->
      send(me, {:blob, byte_size(b)})
      {:ok, %{"sha256" => "abc", "size" => byte_size(b)}}
    end

    Attachments.prepare(Map.put(extra, :put_blob, put), %{"attachments" => [path]})
  end

  test "a file over 10 MB is refused with its size and what to do instead", %{tmp_dir: dir} do
    big = sparse(Path.join(dir, "big.txt"), 12 * @mb)

    assert {:error, msg} = prepare(big)
    assert msg =~ "attachment_too_large:"
    assert msg =~ "12.0 MB"
    assert msg =~ "up to 10 MB"
    assert msg =~ "split it"
    assert msg =~ ~s({"url": ...})
    refute msg =~ "ffmpeg"
    refute_received {:blob, _}
  end

  test "a video over 10 MB is refused with the exact shrink recipe", %{tmp_dir: dir} do
    clip = sparse(Path.join(dir, "clip.mp4"), 11 * @mb)

    assert {:error, msg} = prepare(clip)
    assert msg =~ "attachment_too_large:"
    assert msg =~ Attachments.video_recipe()
    assert msg =~ "about 30 s fits in 10 MB"
    assert msg =~ "-an"
    refute_received {:blob, _}
  end

  test "a file under 10 MB goes up whole and unchanged", %{tmp_dir: dir} do
    ok = Path.join(dir, "ok.mp4")
    File.write!(ok, :binary.copy(<<7>>, 9 * @mb))

    assert {:ok, %{"attachments" => [a]}} = prepare(ok)
    assert a["blob"] == "sha256:abc"
    assert a["bytes"] == 9 * @mb
    assert_received {:blob, n}
    assert n == 9 * @mb
  end

  test "the hub limit is 10 MiB for attachments and for the web composer" do
    assert Attachments.max_blob() == 10 * @mb
    assert Polianka.Config.get(:max_upload_bytes) == 10 * @mb
  end

  test "readable? refuses a figure over the limit", %{tmp_dir: dir} do
    assert Attachments.readable?(sparse(Path.join(dir, "small.png"), 9 * @mb), %{})
    refute Attachments.readable?(sparse(Path.join(dir, "large.png"), 11 * @mb), %{})
  end

  test "the recipe is the same in the refusal, the session prompt and the docs" do
    recipe = Attachments.video_recipe()
    root = Path.expand("../../..", __DIR__)

    assert recipe =~ ~s|-force_key_frames "expr:gte(t,n_forced*2)"|
    assert recipe =~ "-sc_threshold 0"
    assert recipe =~ "-movflags +faststart"
    refute recipe =~ " -g "
    assert File.read!(Path.join(root, "priv/prompts/base.md")) =~ recipe
    assert File.read!(Path.join(root, "docs/architecture.md")) =~ recipe
  end

  describe "the recipe on a real clip" do
    @describetag timeout: 180_000

    setup do
      if System.find_executable("ffmpeg") && System.find_executable("ffprobe"),
        do: :ok,
        else: {:ok, skip: true}
    end

    test "gives a small H.264 file with a keyframe about every 2 s and the index up front", ctx do
      if ctx[:skip] do
        :ok
      else
        dir = ctx.tmp_dir
        src = Path.join(dir, "in.mp4")
        out = Path.join(dir, "out.mp4")

        gen = ~w(ffmpeg -y -loglevel error -f lavfi -i testsrc2=size=1920x1080:rate=30:duration=12
                 -c:v libx264 -b:v 8M -pix_fmt yuv420p) ++ [src]

        assert {_, 0} = System.cmd(hd(gen), tl(gen), env: [], stderr_to_stdout: true)

        cmd =
          Attachments.video_recipe()
          |> String.replace("ffmpeg -i in.mp4", "ffmpeg -y -loglevel error -i #{src}")
          |> String.replace("out.mp4", out)
          |> String.replace(" -c:a aac -ac 1 -b:a 64k", " -an")

        assert {_, 0} = System.cmd("sh", ["-c", cmd], env: [], stderr_to_stdout: true)

        assert File.stat!(out).size < 10 * @mb
        assert File.stat!(out).size < File.stat!(src).size

        head = binary_part(File.read!(out), 0, 65_536)
        assert {_, _} = :binary.match(head, "moov")

        {json, 0} =
          System.cmd("ffprobe", ~w(-v error -select_streams v:0 -show_entries stream=codec_name,pix_fmt,width,height
                                   -of default=nw=1 #{out}), env: [])

        assert json =~ "codec_name=h264"
        assert json =~ "pix_fmt=yuv420p"
        [_, h] = Regex.run(~r/height=(\d+)/, json)
        assert String.to_integer(h) <= 720

        pk_args = ~w(-v error -select_streams v:0 -show_entries packet=pts_time,flags -of csv=p=0 #{out})
        {pk, 0} = System.cmd("ffprobe", pk_args, env: [])

        keys =
          for line <- String.split(pk, "\n", trim: true),
              [t, flags] = String.split(line, ","),
              String.contains?(flags, "K"),
              do: String.to_float(t)

        assert length(keys) >= 5
        gaps = keys |> Enum.chunk_every(2, 1, :discard) |> Enum.map(fn [a, b] -> b - a end)
        assert Enum.all?(gaps, &(&1 > 1.5 and &1 < 2.5))
      end
    end

    test "fits every clip shape into a 1280x720 box without upscaling", ctx do
      if ctx[:skip] do
        :ok
      else
        for {w, h, want} <- [
              {1280, 720, {1280, 720}},
              {1920, 1080, {1280, 720}},
              {1200, 1200, {720, 720}},
              {720, 1280, {406, 720}},
              {640, 360, {640, 360}}
            ] do
          src = Path.join(ctx.tmp_dir, "in_#{w}x#{h}.mp4")
          out = Path.join(ctx.tmp_dir, "out_#{w}x#{h}.mp4")
          lavfi = "testsrc2=size=#{w}x#{h}:rate=30:duration=1"
          gen = ["-y", "-loglevel", "error", "-f", "lavfi", "-i", lavfi, "-c:v", "libx264", "-pix_fmt", "yuv420p", src]
          assert {_, 0} = System.cmd("ffmpeg", gen, env: [], stderr_to_stdout: true)

          cmd =
            Attachments.video_recipe()
            |> String.replace("ffmpeg -i in.mp4", "ffmpeg -y -loglevel error -i #{src}")
            |> String.replace("out.mp4", out)
            |> String.replace(" -c:a aac -ac 1 -b:a 64k", " -an")

          assert {_, 0} = System.cmd("sh", ["-c", cmd], env: [], stderr_to_stdout: true)
          probe = ~w(-v error -select_streams v:0 -show_entries stream=width,height -of csv=p=0 #{out})
          {size, 0} = System.cmd("ffprobe", probe, env: [])
          [ow, oh] = size |> String.trim() |> String.split(",") |> Enum.map(&String.to_integer/1)
          assert {ow, oh} == want
          assert ow <= 1280 and oh <= 720
        end
      end
    end
  end
end
