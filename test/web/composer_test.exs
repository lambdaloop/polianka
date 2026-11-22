defmodule PoliankaWeb.ComposerTest do
  use ExUnit.Case, async: false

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
    t0 = System.monotonic_time(:millisecond)
    r = SessionLive.gather([cards: fn -> Process.sleep(5_000) end, node: fn -> raise "boom" end, tx: fn -> {:ok, 1} end, report: fn -> exit(:x) end], 200)
    assert System.monotonic_time(:millisecond) - t0 < 1_500
    assert r == %{cards: [], node: {:error, :timeout}, tx: {:ok, 1}, report: false}
  end
end
