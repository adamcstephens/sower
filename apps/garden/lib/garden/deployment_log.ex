defmodule Garden.DeploymentLog do
  @moduledoc """
  Batches sanitized per-seed output with bounded producer mailboxes. An
  opt-in local batcher runs independently of the server sender and orders its
  final output before the seed's terminal event.
  """

  use GenServer
  use TypedStruct

  alias SowerClient.Orchestration.SeedDeploymentLog

  @batch_bytes 16_384
  @pending_bytes 65_536
  @flush_interval 100

  typedstruct do
    field :pid, pid(), enforce: true
    field :pending, :atomics.atomics_ref(), enforce: true
    field :local, __MODULE__.t()
    field :signal_gaps, boolean(), default: false
    field :deployment_sid, String.t()
    field :seed_sid, String.t()
    field :send_fun, function()
    field :sequence, non_neg_integer(), default: 0
    field :buffer, binary(), default: ""
    field :timer, reference()
  end

  def start(deployment_sid, seed_sid, opts \\ []) do
    remote = start_batcher(deployment_sid, seed_sid, opts, false)

    case Keyword.get(opts, :local_send_fun) do
      nil ->
        remote

      local_send ->
        %{remote | local: start_batcher(deployment_sid, seed_sid, [send_fun: local_send], true)}
    end
  end

  defp start_batcher(deployment_sid, seed_sid, opts, signal_gaps) do
    pending = :atomics.new(2, signed: false)
    {:ok, pid} = GenServer.start(__MODULE__, {self(), pending, deployment_sid, seed_sid, opts})
    %__MODULE__{pid: pid, pending: pending, signal_gaps: signal_gaps}
  end

  # Reserving capacity before sending bounds both the mailbox and the batch buffer.
  # Output is best effort: a busy/disconnected socket never holds up the command.
  def output(%__MODULE__{} = log, line) do
    line =
      line
      |> String.replace_invalid()
      |> then(&Regex.replace(~r/\x1b\[[0-9;]*[a-zA-Z]/, &1, ""))

    output = line <> "\n"
    if log.local, do: enqueue(log.local, output)
    enqueue(log, output)
  end

  def flush(%__MODULE__{} = log), do: GenServer.call(log.pid, :flush)

  def stop(%__MODULE__{} = log) do
    if log.local, do: GenServer.stop(log.local.pid, :normal)
    GenServer.stop(log.pid, :normal)
  end

  def terminal(%__MODULE__{}, nil, _message), do: :ok

  def terminal(%__MODULE__{local: nil}, observer, message), do: send(observer, message)

  def terminal(%__MODULE__{} = log, observer, message) do
    GenServer.call(log.local.pid, {:terminal, observer, message})
  end

  defp enqueue(_log, ""), do: :ok

  defp enqueue(%__MODULE__{} = log, output) do
    size = boundary(output, min(byte_size(output), @batch_bytes))
    <<chunk::binary-size(^size), rest::binary>> = output

    if :atomics.add_get(log.pending, 1, size) <= @pending_bytes do
      gap = if log.signal_gaps, do: :atomics.exchange(log.pending, 2, 0), else: 0
      send(log.pid, {:output, :binary.copy(chunk), gap})
    else
      :atomics.sub(log.pending, 1, size)
      if log.signal_gaps, do: :atomics.put(log.pending, 2, 1)
    end

    enqueue(log, rest)
  end

  defp boundary(output, size) when size == byte_size(output), do: size

  defp boundary(output, size) do
    if Bitwise.band(:binary.at(output, size), 0xC0) == 0x80,
      do: boundary(output, size - 1),
      else: size
  end

  @impl GenServer
  def init({owner, pending, deployment_sid, seed_sid, opts}) do
    Process.monitor(owner)

    {:ok,
     %__MODULE__{
       pid: self(),
       pending: pending,
       deployment_sid: deployment_sid,
       seed_sid: seed_sid,
       send_fun: Keyword.get(opts, :send_fun, &Garden.Socket.send_deployment_log/1)
     }}
  end

  @impl GenServer
  def handle_info({:output, chunk, gap}, %__MODULE__{} = state) do
    state =
      if gap == 1 do
        flushed = send_batch(state)
        %{flushed | sequence: flushed.sequence + 1}
      else
        state
      end

    state =
      if byte_size(state.buffer) + byte_size(chunk) > @batch_bytes,
        do: send_batch(state),
        else: state

    state = %{state | buffer: state.buffer <> chunk}

    state =
      if byte_size(state.buffer) == @batch_bytes,
        do: send_batch(state),
        else: state

    state =
      if state.buffer != "" and state.timer == nil,
        do: %{state | timer: Process.send_after(self(), :flush, @flush_interval)},
        else: state

    :atomics.sub(state.pending, 1, byte_size(chunk))
    {:noreply, state}
  end

  def handle_info(:flush, %__MODULE__{} = state) do
    {:noreply, send_batch(%{state | timer: nil})}
  end

  def handle_info({:DOWN, _ref, :process, _pid, _reason}, state) do
    {:stop, :normal, state}
  end

  @impl GenServer
  def handle_call(:flush, _from, %__MODULE__{} = state) do
    {:reply, :ok, send_batch(state)}
  end

  def handle_call({:terminal, observer, message}, _from, %__MODULE__{} = state) do
    state = send_batch(state)
    send(observer, message)
    {:reply, :ok, state}
  end

  defp send_batch(%__MODULE__{buffer: ""} = state), do: state

  defp send_batch(%__MODULE__{} = state) do
    sequence = state.sequence + 1

    state.send_fun.(%SeedDeploymentLog{
      deployment_sid: state.deployment_sid,
      seed_sid: state.seed_sid,
      sequence: sequence,
      output: state.buffer
    })

    %{state | sequence: sequence, buffer: ""}
  end
end
