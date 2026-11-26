defmodule PoliankaWeb.UploadDiskTest do
  # TS hub health.py:16-49: an upload that would leave < 2 GiB free is refused cleanly
  use ExUnit.Case, async: false
  alias PoliankaWeb.Uploads

  setup do
    d = Path.join(System.tmp_dir!(), "pk_updisk_#{System.unique_integer([:positive])}")
    Polianka.Config.put_test(:upload_dir, d)

    on_exit(fn ->
      Polianka.Config.delete_test(:upload_dir)
      Polianka.Config.delete_test(:test_upload_free)
      File.rm_rf(d)
    end)

    :ok
  end

  @sha String.duplicate("a", 64)

  test "offer is refused when the disk would drop below 2 GiB" do
    Polianka.Config.put_test(:test_upload_free, fn _ ->
      {:ok, %{size: 10 * Uploads.min_free(), avail: Uploads.min_free() + 50}}
    end)

    assert {:error, :disk_low} = Uploads.offer(@sha, 100, "text/plain", "a.txt")
    assert {:ok, 0} = Uploads.offer(@sha, 10, "text/plain", "a.txt")
  end

  test "a failing free-space check does not refuse" do
    Polianka.Config.put_test(:test_upload_free, fn _ -> raise "df hung" end)
    assert {:ok, 0} = Uploads.offer(@sha, 10, "text/plain", "a.txt")
  end
end
