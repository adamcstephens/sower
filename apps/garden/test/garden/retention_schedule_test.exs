defmodule Garden.RetentionScheduleTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Garden.Scheduler

  test "waits for the next tick, unions schedules in local time and never replays missed minutes" do
    schedules = [
      {:nixos, 5, "15 8 * * *"},
      {:nixos, 5, "*/30 8 * * *"},
      {:nixos, 5, "0 8 * * *"},
      {{:home_manager, nil}, 2, "15 8 * * *"}
    ]

    {:ok, clock} = Agent.start_link(fn -> ~U[2026-12-10 15:59:00Z] end)
    owner = self()

    tick =
      Scheduler.retention_task(schedules, "America/Los_Angeles",
        now: fn -> Agent.get(clock, & &1) end,
        prune: fn target, count ->
          send(owner, {:prune, target, count})
          :ok
        end
      )

    Agent.update(clock, fn _ -> ~U[2026-12-10 16:00:00Z] end)
    tick.()
    tick.()
    assert_received {:prune, :nixos, 5}
    refute_received {:prune, _, _}

    Agent.update(clock, fn _ -> ~U[2026-12-10 16:15:00Z] end)
    tick.()
    assert_received {:prune, :nixos, 5}
    assert_received {:prune, {:home_manager, nil}, 2}
    refute_received {:prune, _, _}

    Agent.update(clock, fn _ -> ~U[2026-12-10 17:01:01Z] end)
    tick.()
    refute_received {:prune, _, _}
  end

  test "does not prune on boot and a failed target does not prevent another target" do
    {:ok, clock} = Agent.start_link(fn -> ~U[2026-12-01 00:01:00Z] end)
    owner = self()

    tick =
      Scheduler.retention_task(
        [{:nixos, 1, "* * * * *"}, {{:managed, "/p"}, 2, "* * * * *"}],
        :utc,
        now: fn -> Agent.get(clock, & &1) end,
        prune: fn target, _count ->
          send(owner, {:prune, target})
          {:error, :unavailable}
        end
      )

    tick.()
    refute_received {:prune, _}
    Agent.update(clock, fn _ -> ~U[2026-12-01 00:02:01Z] end)
    assert capture_log(fn -> tick.() end) =~ "unavailable"
    assert_received {:prune, :nixos}
    assert_received {:prune, {:managed, "/p"}}
  end
end
