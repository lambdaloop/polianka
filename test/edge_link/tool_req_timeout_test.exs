defmodule Polianka.EdgeLink.ToolReqTimeoutTest do
  use ExUnit.Case, async: true

  # EdgeLink.Core.tool_req/4 must hand an unset :timeout to Tools.Dispatch, which picks the
  # longer resume window for hub_send and hub_session. A fixed 15 s default here cut those off.
  test "the core passes no default timeout of its own to Tools.Dispatch" do
    src = File.read!(Path.join(File.cwd!(), "lib/polianka/edge_link/core.ex"))
    [call] = Regex.run(~r/Polianka\.Tools\.Dispatch\.handle\([^\n]*\)/, src)
    refute call =~ "15_000"
    assert call =~ "timeout: opts[:timeout]"
  end
end
