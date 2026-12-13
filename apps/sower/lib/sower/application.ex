defmodule Sower.Application do
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    children = [
      {Cluster.Supervisor,
       [Application.get_env(:libcluster, :topologies, []), [name: Sower.ClusterSupervisor]]},
      SowerWeb.Telemetry,
      Sower.Repo,
      Sower.Forge.Oauth,
      Sower.Forge.WebhookStorage,
      {Finch, name: Sower.Finch},
      {Phoenix.PubSub, name: Sower.PubSub},
      {DynamicSupervisor,
       name: Sower.Orchestration.DeploymentLog.Supervisor, strategy: :one_for_one},
      Sower.Orchestration.DeploymentLog.Pool,
      SowerWeb.Presence,
      {Oban, oban_config()},
      {Task.Supervisor, name: Sower.TaskSupervisor},
      Sower.Orchestration.StaleDeploymentFinalizer,
      SowerWeb.Endpoint,
      :systemd.ready()
    ]

    # See https://hexdocs.pm/elixir/Supervisor.html
    # for other strategies and supported options
    opts = [strategy: :one_for_one, name: Sower.Supervisor]
    Supervisor.start_link(children, opts)
  end

  @oban_testing if Mix.env() == :test, do: :manual, else: :disabled

  defp oban_config do
    [
      repo: Sower.Repo,
      queues: [default: 10],
      cron: [crontab: [{"@hourly", Sower.Workers.CleanupTokens}]],
      testing: @oban_testing
    ]
  end

  # Tell Phoenix to update the endpoint configuration
  # whenever the application is updated.
  @impl true
  def config_change(changed, _new, removed) do
    SowerWeb.Endpoint.config_change(changed, removed)
    :ok
  end
end
