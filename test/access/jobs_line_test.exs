defmodule Polianka.AccessJobsLineTest do
  @moduledoc """
  A session with jobs on but no host listed gets no job route, so every job asks. The access line said
  "jobs on" for it, which read as a grant. It now says each job asks.
  """
  use ExUnit.Case, async: true
  alias Polianka.Access

  defp rec(extra) do
    Map.merge(
      %{
        "rw" => [],
        "nodelete" => [],
        "network" => "off",
        "jobs" => false,
        "job_hosts" => [],
        "masked" => [],
        "commit" => false
      },
      extra
    )
  end

  test "jobs on with no host says each job asks" do
    assert Access.line(rec(%{"jobs" => true})) =~ "jobs on, no hosts: each job asks"
  end

  test "jobs on with a host names the job route; jobs off stays off" do
    line = Access.line(rec(%{"jobs" => true, "job_hosts" => ["login2: bjobs"]}))
    assert line =~ "jobs on"
    refute line =~ "each job asks"
    assert Access.line(rec(%{})) =~ "jobs off"
  end
end
