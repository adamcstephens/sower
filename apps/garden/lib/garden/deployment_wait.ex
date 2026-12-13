defmodule Garden.DeploymentWait do
  @moduledoc """
  Observes a local deployment without coupling execution to the admin connection.

  The request ID correlates the manifest; its seed IDs define the terminal
  results required for completion. Enqueue-only clients stop at the manifest.
  Opt-in log batches share a bounded mailbox allowance across all seeds;
  terminal results are never charged. Disconnects end observation, not work.
  """

  use TypedStruct

  alias SowerClient.Orchestration.SeedDeploymentLog

  @log_slots 16

  typedstruct module: Watch do
    @moduledoc "Socket-side request correlation, removed when the observer exits."
    field :pid, pid(), enforce: true
    field :monitor, reference(), enforce: true
    field :ref, String.t(), enforce: true
    field :log_slots, :atomics.atomics_ref()
  end

  typedstruct module: State do
    @moduledoc "Connection-owned deadline and seed IDs awaiting terminal results."
    field :request_id, String.t(), enforce: true
    field :wait, boolean(), enforce: true
    field :deadline, integer(), enforce: true
    field :emit, function(), enforce: true
    field :worker_monitor, reference()
    field :pending, MapSet.t()
    field :exit_code, integer(), default: 0
  end

  def log_sender(_pid, _request_id, nil), do: nil

  def log_sender(pid, request_id, slots) do
    fn %SeedDeploymentLog{} = batch ->
      if :atomics.add_get(slots, 1, 1) <= @log_slots do
        send(pid, {:deployment_wait, request_id, {:log, batch, slots}})
      else
        :atomics.sub(slots, 1, 1)
      end
    end
  end

  def observe(request_id, timeout_ms, emit, wait) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    emit.(:ok, %{event: :checking, request_id: request_id})

    await(%State{
      request_id: request_id,
      wait: wait,
      deadline: deadline,
      emit: emit
    })
  end

  defp await(%State{} = state) do
    remaining = state.deadline - System.monotonic_time(:millisecond)
    if remaining > 0, do: receive_event(state, remaining), else: timed_out(state)
  end

  defp receive_event(%State{} = state, remaining) do
    request_id = state.request_id

    receive do
      {:deployment_wait, ^request_id, :empty} ->
        current(state)

      {:deployment_wait, ^request_id, {:deployment, %{skipped: true, already_deployed: true}}} ->
        current(state)

      {:deployment_wait, ^request_id, {:deployment, %{skipped: true}}} ->
        error(state, "Deployment already requested; completion could not be confirmed.")

      {:deployment_wait, ^request_id, {:deployment, deployment}} ->
        queued(state, deployment)

      {:deployment_wait, ^request_id, {:running, pid}} ->
        await(%{state | worker_monitor: Process.monitor(pid)})

      {:DOWN, ref, :process, _pid, reason} when ref == state.worker_monitor ->
        error(
          state,
          "Deployment ended before all seed results were confirmed: #{Exception.format_exit(reason)}"
        )

      {:deployment_wait, ^request_id, {:started, sid}} when not is_nil(state.pending) ->
        if MapSet.member?(state.pending, sid), do: state.emit.(:ok, %{event: :started, sid: sid})
        await(state)

      {:deployment_wait, ^request_id, {:log, %SeedDeploymentLog{} = batch, slots}}
      when not is_nil(state.pending) ->
        result =
          if MapSet.member?(state.pending, batch.seed_sid) do
            output = Regex.replace(~r/[\x00-\x08\x0B-\x1F\x7F-\x9F]/u, batch.output, "")

            state.emit.(:ok, %{
              event: :log,
              sid: batch.seed_sid,
              sequence: batch.sequence,
              output: output
            })
          end

        :atomics.sub(slots, 1, 1)
        if match?({:error, _}, result), do: 1, else: await(state)

      {:deployment_wait, ^request_id, {:succeeded, sid}} when not is_nil(state.pending) ->
        terminal(state, %{event: :succeeded, sid: sid})

      {:deployment_wait, ^request_id, {:failed, sid, reason}} when not is_nil(state.pending) ->
        terminal(state, %{event: :failed, sid: sid, reason: reason})

      {:deployment_wait, ^request_id, {:rejected, reason}} ->
        error(state, reason)

      {:deployment_wait, ^request_id, :disconnected} when is_nil(state.pending) ->
        error(state, "Server disconnected before confirming the deployment; work may still run.")

      {:DOWN, _ref, :process, _pid, _reason} when is_nil(state.worker_monitor) ->
        error(
          state,
          "Garden socket stopped before confirming the deployment; work may still run."
        )

      {:tcp_closed, _client} ->
        1

      {:tcp_error, _client, _reason} ->
        1
    after
      remaining -> timed_out(state)
    end
  end

  defp timed_out(%State{} = state),
    do: error(state, "Timed out waiting for the deployment; work may still run.")

  defp queued(%State{} = state, %SowerClient.Orchestration.Deployment{} = deployment) do
    seeds = Enum.map(deployment.seed_deployments, &Map.take(&1.seed, [:sid, :name, :seed_type]))

    if seeds == [] do
      error(state, "No seeds accepted.")
    else
      state.emit.(:ok, %{event: :queued, deployment_id: deployment.sid, seeds: seeds})
      if state.wait, do: await(%{state | pending: MapSet.new(seeds, & &1.sid)}), else: 0
    end
  end

  defp terminal(%State{} = state, event) do
    if MapSet.member?(state.pending, event.sid) do
      state.emit.(:ok, event)
      pending = MapSet.delete(state.pending, event.sid)
      exit_code = if event.event == :failed, do: 1, else: state.exit_code

      if MapSet.size(pending) == 0,
        do: exit_code,
        else: await(%{state | pending: pending, exit_code: exit_code})
    else
      await(state)
    end
  end

  defp current(%State{} = state) do
    state.emit.(:ok, %{event: :current})
    0
  end

  defp error(%State{} = state, reason) do
    state.emit.(:error, reason)
    1
  end
end
