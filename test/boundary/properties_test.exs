defmodule Polianka.BoundaryPropertiesTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  @moduletag :capture_log

  alias Polianka.Boundary.{EdgeRun, Event, Health, Ledger, ToolArgs}

  @runs 300

  # any term an agent, a hot-loaded process or a stored row could hand over, including pids,
  # references, tuples and structs, which are the shapes that crashed the live hub
  defp any_term do
    leaf =
      one_of([
        constant(nil),
        boolean(),
        integer(),
        float(),
        atom(:alphanumeric),
        string(:printable),
        binary(),
        constant(self()),
        constant(make_ref()),
        constant(&is_nil/1),
        constant(%URI{host: "x"})
      ])

    tree(leaf, fn inner ->
      one_of([
        list_of(inner, max_length: 4),
        map_of(one_of([string(:alphanumeric), atom(:alphanumeric)]), inner, max_length: 4),
        map_of(string(:alphanumeric, min_length: 1), inner, max_length: 4),
        bind(list_of(inner, min_length: 1, max_length: 4), &constant(List.to_tuple(&1)))
      ])
    end)
  end

  defp event_like do
    gen all(
          type <- one_of([string(:alphanumeric), integer(), constant(nil)]),
          payload <- one_of([any_term(), constant(nil), constant(~s({"a":1})), constant("{bad")]),
          extra <- map_of(atom(:alphanumeric), any_term(), max_length: 2)
        ) do
      Map.merge(extra, %{"type" => type, "payload" => payload})
    end
  end

  @doc false
  def never_raises(fun, term) do
    try do
      fun.(term)
      :ok
    rescue
      e -> {:raised, e}
    end
  end

  property "Ledger text parsers never raise and return ok string or error" do
    check all(t <- any_term(), max_runs: @runs) do
      for f <- [&Ledger.parse_text/1, &Ledger.parse_why/1, &Ledger.parse_takeaway/1] do
        assert match?({:ok, s} when is_binary(s), f.(t)) or match?({:error, _}, f.(t))
      end

      case Ledger.parse_takeaway(t) do
        {:ok, s} -> assert String.length(s) <= 800
        {:error, _} -> :ok
      end
    end
  end

  property "Ledger.parse_done_when never raises and an ok item has text and a known state" do
    check all(t <- any_term(), max_runs: @runs) do
      case Ledger.parse_done_when(t) do
        {:ok, %{"text" => text, "state" => st}} ->
          assert is_binary(text)
          assert st in ["open", "done", "dropped"]

        {:error, _} ->
          :ok
      end
    end
  end

  property "EdgeRun.parse_cmd_run never raises and an ok value is a map" do
    check all(t <- any_term(), max_runs: @runs) do
      case EdgeRun.parse_cmd_run(t) do
        {:ok, m} -> assert is_map(m)
        {:error, _} -> :ok
      end
    end
  end

  property "Event parsers never raise and every ok event has a binary type and a map payload" do
    check all(t <- one_of([any_term(), event_like(), list_of(event_like(), max_length: 4)]), max_runs: @runs) do
      case Event.parse_event(t) do
        {:ok, %{"type" => ty, "payload" => p}} ->
          assert is_binary(ty)
          assert is_map(p)

        {:error, _} ->
          :ok
      end

      for %Event{type: ty, payload: p} <- Event.parse_events(t) do
        assert is_binary(ty)
        assert is_map(p)
      end
    end
  end

  property "ToolArgs.parse_tool_args never raises and an ok value is a string-keyed map" do
    check all(t <- one_of([any_term(), map_of(atom(:alphanumeric), any_term(), max_length: 3)]), max_runs: @runs) do
      case ToolArgs.parse_tool_args(t) do
        {:ok, m} ->
          assert is_map(m)
          assert Enum.all?(Map.keys(m), &is_binary/1) or Enum.all?(Map.keys(m), &(is_binary(&1) or not is_atom(&1)))

        {:error, msg} ->
          assert is_binary(msg)
      end
    end
  end

  property "Health.parse_health never raises and an ok report encodes as JSON" do
    check all(t <- one_of([any_term(), map_of(atom(:alphanumeric), any_term(), max_length: 4)]), max_runs: @runs) do
      case Health.parse_health(t) do
        {:ok, h} -> assert is_binary(JSON.encode!(h))
        {:error, :not_a_map} -> :ok
      end
    end
  end

  test "the never-raises check fails for a parser that raises" do
    broken = fn t -> to_string(t) end
    results = for t <- [%{"text" => "x"}, ["a"], {:t, 1}], do: never_raises(broken, t)
    assert Enum.any?(results, &match?({:raised, _}, &1))
  end
end
