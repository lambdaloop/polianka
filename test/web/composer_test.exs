defmodule PoliankaWeb.ComposerTest do
  use ExUnit.Case, async: true

  alias PoliankaWeb.SessionLive
  alias PoliankaWeb.SessionLive.Md

  test "H19: dunder names and paths keep their underscores" do
    h = Md.render("call __init__ in my_mod/__init__.py and _real emphasis_")
    assert h =~ "__init__"
    assert h =~ "my_mod/__init__.py"
    refute h =~ "<strong>init</strong>"
    assert h =~ "<em>real emphasis</em>"
  end

  test "H42: a bad max_uses is a clean error, not a crash" do
    b = %{"d12_class" => "upload", "paths" => "/tmp/x", "max_uses" => "lots"}
    assert {:error, {:bad_arg, _}} = PoliankaWeb.Actions.create_grant("t1", b)
    assert {:error, {:bad_arg, _}} = PoliankaWeb.Actions.create_grant("t1", Map.put(b, "max_uses", "-3"))
  end

  @tag :tmp_dir
  test "H52: images are re-encoded to JPEG no larger than 2048 px", %{tmp_dir: d} do
    case System.find_executable("convert") do
      nil ->
        :ok

      exe ->
        png = Path.join(d, "big.png")
        {_, 0} = System.cmd(exe, ["-size", "3000x1000", "xc:red", png])
        assert {:ok, <<0xFF, 0xD8, _::binary>> = j} = PoliankaWeb.Uploads.jpeg(File.read!(png))
        out = Path.join(d, "o.jpg")
        File.write!(out, j)
        {dims, 0} = System.cmd(System.find_executable("identify") || exe, ["-format", "%w %h", out])
        assert dims =~ "2048 683"
    end

    assert :error = PoliankaWeb.Uploads.jpeg("not an image")
  end

  test "robustness 6: a slow or crashing mount read degrades to a placeholder" do
    me = self()
    # the slow read blocks until killed (no sleep length to race): gather must give up at its deadline and
    # kill it. The deadline is far above what load can delay the quick reads by, so only the blocked read misses it.
    slow = fn ->
      send(me, {:slow, self()})
      receive do: (:never -> :ok)
    end

    r =
      SessionLive.gather(
        [cards: slow, node: fn -> raise "boom" end, tx: fn -> {:ok, 1} end, report: fn -> exit(:x) end],
        3_000
      )

    assert r == %{cards: [], node: {:error, :timeout}, tx: {:ok, 1}, report: false}
    assert_received {:slow, pid}
    refute Process.alive?(pid), "the timed-out read is killed, not left running"
  end
end
