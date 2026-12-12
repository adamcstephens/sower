defmodule Garden.DeploymentWaitTest do
  use ExUnit.Case, async: true

  alias SowerClient.Orchestration.Deployment

  test "waits for each accepted terminal result even after failure and server disconnect" do
    parent = self()
    task = Task.async(fn -> observe(parent) end)
    event(task.pid, {:started, "a"})
    event(task.pid, {:deployment, deployment()})
    assert_receive {:ok, %{event: :started, sid: "a"}}
    event(task.pid, {:failed, "a", "switch failed"})
    event(task.pid, {:succeeded, "a"})
    event(task.pid, :disconnected)
    event(task.pid, {:succeeded, "unknown"})
    send(task.pid, {:deployment_wait, "other", {:succeeded, "b"}})
    assert_receive {:ok, %{event: :failed, sid: "a", reason: "switch failed"}}
    refute Task.yield(task, 20)
    event(task.pid, {:succeeded, "b"})
    assert Task.await(task) == 1
    assert_received {:ok, %{event: :succeeded, sid: "b"}}
    refute_received {:ok, %{event: :succeeded, sid: "a"}}
  end

  test "enqueue-only waits for the manifest, not the workers" do
    parent = self()
    task = Task.async(fn -> observe(parent, false) end)
    event(task.pid, :accepted)
    refute Task.yield(task, 20)
    event(task.pid, {:deployment, deployment()})
    assert Task.await(task) == 0

    assert_received {:ok,
                     %{event: :queued, deployment_id: "dep", seeds: [%{sid: "a"}, %{sid: "b"}]}}
  end

  test "previously successful and empty plans report current" do
    for message <- [
          :empty,
          {:deployment, Map.merge(deployment(), %{skipped: true, already_deployed: true})}
        ] do
      event(self(), message)
      assert observe(self()) == 0
      assert_received {:ok, %{event: :current}}
      refute_received {:ok, %{event: :queued}}
    end
  end

  test "an in-flight duplicate or a legacy skip is not confirmed success" do
    for flag <- [nil, false] do
      event(
        self(),
        {:deployment, Map.merge(deployment(), %{skipped: true, already_deployed: flag})}
      )

      assert observe(self()) == 1
      assert_received {:error, "Deployment already requested; completion could not be confirmed."}
      refute_received {:ok, %{event: :current}}
    end
  end

  test "an exited coordinator does not strand unresolved seeds" do
    parent = self()

    worker =
      spawn(fn ->
        receive do
          :stop -> :ok
        end
      end)

    task = Task.async(fn -> observe(parent) end)
    event(task.pid, {:deployment, deployment()})
    event(task.pid, {:running, worker})
    event(task.pid, {:succeeded, "a"})
    assert_receive {:ok, %{event: :succeeded, sid: "a"}}
    Process.exit(worker, :kill)
    assert Task.await(task) == 1
    assert_received {:error, "Deployment ended before all seed results were confirmed: killed"}
  end

  test "timeout and disconnect distinguish unconfirmed results from failed execution" do
    event(self(), :disconnected)
    assert observe(self()) == 1
    assert_received {:error, "Server disconnected" <> _}
    event(self(), {:deployment, deployment()})
    event(self(), {:started, "a"})
    assert observe(self(), true, 5) == 1
    assert_received {:error, "Timed out" <> _}
    refute_received {:ok, %{event: :failed}}
  end

  test "passes through a rejection reason" do
    event(self(), {:rejected, "no seed available"})
    assert observe(self()) == 1
    assert_received {:error, "no seed available"}
  end

  defp observe(parent, wait \\ true, timeout \\ 1000) do
    Garden.DeploymentWait.observe(
      "request",
      timeout,
      fn kind, data -> send(parent, {kind, data}) end,
      wait
    )
  end

  defp event(pid, event), do: send(pid, {:deployment_wait, "request", event})

  defp deployment do
    Deployment.cast!(%{
      sid: "dep",
      request_id: "request",
      seed_deployments:
        for(
          sid <- ["a", "b"],
          do: %{
            subscription_sid: "sub",
            seed: %{sid: sid, name: sid, seed_type: "nixos", artifact: "/nix/store/a"}
          }
        )
    })
  end
end
