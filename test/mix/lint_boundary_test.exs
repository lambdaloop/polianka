defmodule Mix.Tasks.Lint.BoundaryTest do
  use ExUnit.Case, async: true
  alias Mix.Tasks.Lint.Boundary

  @dot """
  digraph "xref graph" {
    "lib/polianka/topic/server.ex"
    "lib/polianka/topic/server.ex" -> "lib/polianka/session/server.ex" [label="(compile)"]
    "lib/polianka/topic/server.ex" -> "lib/polianka/flags.ex"
    "lib/polianka/session/server.ex" -> "lib/polianka/topic/server.ex"
    "lib/polianka_web/live/x.ex" -> "lib/polianka/edge/runtime.ex" [label="(export)"]
  }
  """

  @modules %{
    "lib/polianka/topic/server.ex" => ["Polianka.Topic.Server"],
    "lib/polianka/session/server.ex" => ["Polianka.Session.Server"],
    "lib/polianka/edge/runtime.ex" => ["Polianka.Edge.Runtime"],
    "lib/polianka/flags.ex" => ["Polianka.Flags"],
    "lib/polianka_web/live/x.ex" => ["PoliankaWeb.XLive"]
  }

  test "parse_dot reads edges" do
    assert {"lib/polianka/topic/server.ex", "lib/polianka/session/server.ex"} in Boundary.parse_dot(@dot)
    assert length(Boundary.parse_dot(@dot)) == 4
  end

  test "core to edge dependencies are found, edge to core and core to neutral are not" do
    assert Boundary.violations(Boundary.parse_dot(@dot), @modules) == [
             {"lib/polianka/topic/server.ex", "lib/polianka/session/server.ex"},
             {"lib/polianka_web/live/x.ex", "lib/polianka/edge/runtime.ex"}
           ]
  end

  test "an injected new call is reported" do
    edges = Boundary.parse_dot(@dot) ++ [{"lib/polianka/flags.ex", "lib/polianka/edge/runtime.ex"}]
    mods = %{@modules | "lib/polianka/flags.ex" => ["Polianka.Core.Flags"]}
    assert {"lib/polianka/flags.ex", "lib/polianka/edge/runtime.ex"} in Boundary.violations(edges, mods)
  end

  test "defined_modules finds nested modules with full names" do
    assert Boundary.defined_modules("defmodule A.B do\n defmodule C do\n end\nend\ndefmodule D do end") == [
             "A.B",
             "A.B.C",
             "D"
           ]
  end
end
