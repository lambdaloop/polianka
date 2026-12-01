defmodule JcodeProtocol do
  @moduledoc """
  The jcode supervisor protocol v1 (`jcode/protocol/supervisor.v1.schema.json`).

  - `JcodeProtocol.Frame`: one NDJSON frame, envelope rules, `decode/1` and `encode/1`.
  - `JcodeProtocol.Lines`: an NDJSON receive buffer with the frame size cap.
  - `JcodeProtocol.Schema`: the schema, loaded at compile time, and a validator for its subset.
  """

  @doc "Protocol version carried in every frame's `v`."
  def version, do: 1

  @doc "Largest frame in bytes, newline excluded (1 MiB)."
  def max_frame_bytes, do: 1_048_576
end
