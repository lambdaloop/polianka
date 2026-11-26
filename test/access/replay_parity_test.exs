defmodule Polianka.Access.ReplayParityTest do
  @moduledoc """
  Replays declared access maps taken from a core.db COPY (never the live one) through the sandbox write list
  with `:access_record` off and on. The maps are extracted offline into the JSON file named by
  `ACCESS_REPLAY_JSON`. Without it the test uses a small synthetic set. Mismatches must be 0.
  """
  use ExUnit.Case, async: false
  alias Polianka.Sandbox.Session

  @synthetic [
    %{"write" => ["/w/a/**"], "network" => "off", "commit" => true},
    %{"write" => [], "data_write" => ["/d"], "jobs" => true},
    %{"write" => false, "read" => ["**"]},
    %{"network" => "hub_only", "cwd" => "/w/x", "write_notes" => true}
  ]

  defp maps do
    case System.get_env("ACCESS_REPLAY_JSON") do
      nil -> Enum.map(@synthetic, &%{"acc" => &1, "id" => "s_syn"})
      f -> f |> File.read!() |> Jason.decode!()
    end
  end

  @tag :tmp_dir
  test "the record's write list is the declared words resolved against the cwd over every replayed map", %{tmp_dir: run} do
    ms = maps()

    mismatches =
      for m <- ms,
          declared = declared_writes(m["acc"], run) |> Enum.map(&norm(&1, run)),
          inp =
            Session.input(id: m["id"], access: m["acc"], cwd: run, repo: run, run: run, role: "root", landlock: false),
          Enum.sort(Enum.map(inp.access["write"], &norm(&1, run))) != Enum.sort(declared),
          do: {m["id"], declared, inp.access["write"]}

    assert mismatches == []
    assert ms != []
  end

  # the record resolves a declared word against the cwd and drops a trailing glob (cases 13, 16);
  # the sandbox list keeps `/**` on a missing folder so it is created
  defp norm(w, cwd), do: w |> String.replace(~r{(^|/)\*\*$}, "") |> Path.expand(cwd)

  # what the removed old path computed (`access.write`: false none, absent or true the cwd, a list itself)
  defp declared_writes(acc, cwd) do
    case acc["write"] do
      false -> []
      nil -> [cwd]
      true -> [cwd]
      w -> List.wrap(w)
    end
  end
end
