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
end
