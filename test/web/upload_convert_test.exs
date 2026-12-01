defmodule PoliankaWeb.UploadConvertTest do
  use ExUnit.Case, async: true

  alias PoliankaWeb.Uploads

  @tag :tmp_dir
  test "B205: the image converter runs with memory, area and time limits", %{tmp_dir: d} do
    log = Path.join(d, "args")
    exe = Path.join(d, "fake-convert")
    File.write!(exe, "#!/bin/sh\necho \"$@\" > '#{log}'\nprintf '\\377\\330jpeg'\n")
    File.chmod!(exe, 0o755)
    Polianka.Config.put_test(:convert_exe, exe)

    assert {:ok, <<0xFF, 0xD8, _::binary>>} = Uploads.jpeg("bytes")
    args = File.read!(log)
    assert args =~ "-limit memory"
    assert args =~ "-limit area"
    assert args =~ "-limit time"
  end

  @tag :tmp_dir
  test "B205b: a converter that prints and exits at once never takes the caller down", %{tmp_dir: d} do
    exe = Path.join(d, "fast-convert")
    File.write!(exe, "#!/bin/sh\nprintf '\\377\\330jpeg'\nhead -c 300000 /dev/zero\n")
    File.chmod!(exe, 0o755)
    Polianka.Config.put_test(:convert_exe, exe)
    on_exit(fn -> Polianka.Config.delete_test(:convert_exe) end)

    for _ <- 1..50 do
      assert {:ok, <<0xFF, 0xD8, _::binary>>} = Uploads.jpeg("bytes")
    end
  end
end
