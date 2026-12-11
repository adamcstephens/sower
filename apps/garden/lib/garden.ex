defmodule Garden do
  @moduledoc """
  Public API for the Garden application.
  """

  alias Garden.Socket

  @doc """
  Request a reload of the garden service.

  The socket defers the service restart until current deployments finish.

  Invoked by the SIGHUP handler in `Garden.SignalHandler`, which is what
  systemd `ExecReload` sends.
  """
  def request_reload() do
    :persistent_term.put(:sower_pending_reload, true)

    case Process.whereis(Socket) do
      nil -> :ok
      pid -> send(pid, :check_pending_reload)
    end

    :ok
  end

  @doc """
  Atomically checks and clears the pending reload flag.
  """
  def take_pending_reload() do
    case :persistent_term.get(:sower_pending_reload, false) do
      true ->
        :persistent_term.erase(:sower_pending_reload)
        true

      false ->
        false
    end
  end

  defdelegate reload_garden_service, to: Socket
end
