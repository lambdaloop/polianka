defmodule PoliankaWeb.ResultLookupTest do
  use ExUnit.Case, async: false

  alias Polianka.Core.Indexes
  alias PoliankaWeb.Read.Reports

  setup do
    if Process.whereis(Indexes), do: :ok, else: start_supervised!({Indexes, store: nil, rebuild: false})
    :ok
  end

  test "a result id is looked up in the id index, not by starting every topic" do
    Indexes.note("t-res-1", [%{"type" => "result.created", "payload" => %{"result" => %{"id" => "r-res-1"}}}])

    assert Reports.candidate_topics("r-res-1", []) == ["t-res-1"]
    assert Reports.candidate_topics("r-res-1", topic: "other") == ["other"]
  end

  test "an unknown id with a ready index names no topic to scan" do
    was = Indexes.ready?()
    :ets.insert(:polianka_session_index, {:ready, true})
    unless was, do: on_exit(fn -> :ets.delete(:polianka_session_index, :ready) end)
    assert Reports.candidate_topics("r-nobody", []) == []
    assert Reports.result("r-nobody") == {:error, :not_found}
  end
end
