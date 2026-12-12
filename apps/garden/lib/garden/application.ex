defmodule Garden.Application do
  # See https://hexdocs.pm/elixir/Application.html
  # for more information on OTP Applications
  @moduledoc """
  Starts Garden's local services, scheduler and server socket.

  The admin socket remains available while the server connection retries.
  """

  use Application

  @impl Application
  def start(_type, _args) do
    Garden.SignalHandler.attach()

    children = [
      {Garden.Storage, []},
      {Task.Supervisor, name: Garden.TaskSupervisor},
      {Garden.AdminSocket, []},
      :systemd.ready(),
      Garden.Scheduler,
      {Garden.Socket, []}
    ]

    # See https://hexdocs.pm/elixir/Supervisor.html
    # for other strategies and supported options
    opts = [strategy: :one_for_one, name: Garden.Supervisor]
    Supervisor.start_link(children, opts)
  end
end
