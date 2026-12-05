defmodule Polianka.TopicSandboxGuardTest do
  @moduledoc "A topic sandbox (POLIANKA_ROLE=topic, no node name or cookie) gets a clear refusal, not an rpc error."
  use ExUnit.Case, async: true

  for {script, action} <- [
        {"scripts/hot-reload.sh", "hot-reload-polianka-elixir"},
        {"scripts/restart.sh", "restart-polianka-elixir"}
      ] do
    for env <- [[{"POLIANKA_ROLE", "topic"}], [{"RELEASE_DISTRIBUTION", "none"}]] do
      test "#{script} exits 6 under #{inspect(env)} and names hub_action #{action}" do
        {out, code} = System.cmd("bash", [unquote(script)], env: unquote(Macro.escape(env)), stderr_to_stdout: true)

        assert code == 6
        assert out =~ "hub_action #{unquote(action)}"
        refute out =~ "rpc"
      end
    end
  end
end
