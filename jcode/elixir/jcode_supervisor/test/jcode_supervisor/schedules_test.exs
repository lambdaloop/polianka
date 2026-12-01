defmodule JcodeSupervisor.SchedulesTest do
  use ExUnit.Case, async: true

  alias JcodeProtocol.Schema
  alias JcodeSupervisor.Schedules

  defp at(ms), do: DateTime.utc_now() |> DateTime.add(ms, :millisecond) |> DateTime.to_iso8601()

  defp body(id, at, extra \\ %{}) do
    Map.merge(
      %{"session_id" => "ses_a", "schedule_id" => id, "at" => at, "task" => "check CI", "target" => "resume"},
      Map.merge(%{"priority" => "normal"}, extra)
    )
  end

  setup do
    {:ok, pid} = Schedules.start_link(owner: self())
    %{pid: pid}
  end

  test "a schedule fires into the owner at its time as a schedule_fired deliver body and leaves the table", %{pid: pid} do
    due = at(150)
    assert {:ok, %{"next_fire_at" => ^due} = res} = Schedules.create(pid, body("s1", due))
    assert :ok = Schema.validate_body("schedule.create", :res, res)
    refute_receive {:schedules, _}, 50

    assert_receive {:schedules, {:fired, event}}, 1_000

    assert event == %{
             "event_id" => "schedule_fired-s1",
             "session_id" => "ses_a",
             "kind" => "schedule_fired",
             "wake" => false,
             "payload" => %{"schedule_id" => "s1", "at" => due}
           }

    assert :ok = Schema.validate_body("deliver", :req, event)
    assert :ok = Schema.validate(%{"$ref" => "#/$defs/ScheduleFiredPayload"}, event["payload"])
    assert Schedules.list(pid) == []
  end

  test "a past-due schedule fires at once", %{pid: pid} do
    assert {:ok, _} = Schedules.create(pid, body("old", at(-60_000)))
    assert_receive {:schedules, {:fired, %{"event_id" => "schedule_fired-old"}}}, 200
  end

  test "create is idempotent by schedule_id: the same body is a no-op", %{pid: pid} do
    due = at(300)
    assert {:ok, _} = Schedules.create(pid, body("s1", due))
    assert {:ok, _} = Schedules.create(pid, body("s1", due))
    assert [%{"schedule_id" => "s1"}] = Schedules.list(pid)
    assert_receive {:schedules, {:fired, %{"event_id" => "schedule_fired-s1"}}}, 1_000
    refute_receive {:schedules, _}, 400
  end

  test "a changed body replaces the timer", %{pid: pid} do
    assert {:ok, _} = Schedules.create(pid, body("s1", at(100)))
    later = at(600)
    assert {:ok, %{"next_fire_at" => ^later}} = Schedules.create(pid, body("s1", later, %{"task" => "new"}))
    assert [%{"task" => "new", "at" => ^later, "next_fire_at" => ^later}] = Schedules.list(pid)
    refute_receive {:schedules, _}, 300
    assert_receive {:schedules, {:fired, %{"payload" => %{"at" => ^later}}}}, 1_000
    refute_receive {:schedules, _}, 200
  end

  test "cancel stops the timer; an unknown id is ok", %{pid: pid} do
    assert {:ok, _} = Schedules.create(pid, body("s1", at(100)))
    assert :ok = Schedules.cancel(pid, "s1")
    assert :ok = Schedules.cancel(pid, "nope")
    assert Schedules.list(pid) == []
    refute_receive {:schedules, _}, 300
  end

  test "list: soonest first, Schedule shape, filtered by session", %{pid: pid} do
    assert {:ok, _} = Schedules.create(pid, body("late", at(120_000)))
    assert {:ok, _} = Schedules.create(pid, body("soon", at(60_000), %{"session_id" => "ses_b", "target" => "spawn"}))
    list = Schedules.list(pid)
    assert Enum.map(list, & &1["schedule_id"]) == ["soon", "late"]
    assert :ok = Schema.validate_body("schedule.list", :res, %{"schedules" => list})
    assert [%{"schedule_id" => "soon", "target" => "spawn"}] = Schedules.list(pid, %{"session_id" => "ses_b"})
    assert Schedules.list(pid, %{"session_id" => "ses_x"}) == []
  end

  test "every and a bad or missing at are refused", %{pid: pid} do
    every = body("e", nil) |> Map.delete("at") |> Map.put("every", "30m")
    assert {:error, :bad_request, "every is not supported" <> _} = Schedules.create(pid, every)
    assert {:error, :bad_request, _} = Schedules.create(pid, Map.put(every, "at", at(1_000)))
    assert {:error, :bad_request, "at is required"} = Schedules.create(pid, Map.delete(body("m", nil), "at"))
    assert {:error, :bad_request, _} = Schedules.create(pid, body("b", "tomorrow"))
    assert Schedules.list(pid) == []
  end
end
