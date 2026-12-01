defmodule JcodeSupervisor.TestHelpers do
  @moduledoc false

  @fake Path.expand("fake_rust.py", __DIR__)

  def fake, do: @fake

  @doc "A short runtime root (Unix socket paths are limited to ~108 bytes)."
  def tmp_root do
    root = Path.join("/tmp", "jsv-test-" <> Integer.to_string(System.unique_integer([:positive])))
    File.rm_rf!(root)
    root
  end

  def read_log(path) do
    case File.read(path) do
      {:ok, text} -> text |> String.split("\n", trim: true) |> Enum.map(&JSON.decode!/1)
      {:error, _} -> []
    end
  end

  def os_alive?(pid), do: match?({_, 0}, System.cmd("kill", ["-0", Integer.to_string(pid)], stderr_to_stdout: true))
end
