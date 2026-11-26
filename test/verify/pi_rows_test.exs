defmodule Polianka.Verify.PiRowsTest do
  @moduledoc """
  Parity verify, host-pi rows: only pi → jcode is kept (G59 G60). Sessions no longer run on pi, so the pi host
  rows (G50-G58) and the jcode → pi export are gone.
  """
  use ExUnit.Case, async: true

  alias Polianka.Pi.Import

  test "G59 G60: pi tool results import to jcode" do
    assert [%{"role" => "user", "content" => [%{"type" => "text", "text" => "[tool result bash]\nout"}]}] =
             Import.to_jcode_messages([
               %{"role" => "toolResult", "toolCallId" => "x", "toolName" => "bash", "content" => "out"}
             ])

    assert String.starts_with?(Import.new_session_id(), "session_pi_")
  end
end
