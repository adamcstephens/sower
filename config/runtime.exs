import Config

if config_env() in [:dev, :test] do
  config :req, default_options: [plugins: [SowerClient.Proxy]]
end

if config_env() == :dev do
  config :live_debugger,
    ip: {127, 0, 0, 1},
    port: String.to_integer(System.get_env("SOWER_DEV_DEBUGGER_PORT", "4007"))

  if Code.ensure_loaded?(Garden.Config) and Code.ensure_loaded?(Garden.Scheduler) do
    Code.ensure_loaded!(Garden.VM.Network)
    Code.ensure_loaded!(Garden.ActivatorClient)

    config :garden, Garden.Scheduler, timezone: Garden.Scheduler.get_timezone()

    garden =
      Garden.Config.load(%{
        access_token_file: Path.expand("../.dev-api-token", __DIR__),
        endpoint: System.get_env("SOWER_DEV_URL", "http://127.0.0.1:7150"),
        state_directory: Path.expand("../_build", __DIR__)
      })

    config :garden, :activator_socket, garden.activator_socket

    config :vm_manager,
      state_directory: Path.join(garden.state_directory, "vm-manager"),
      budgets: [
        vms: garden.vm_capacity.vms,
        cpus: garden.vm_capacity.cpus,
        memory: garden.vm_capacity.memory,
        scratch_bytes: garden.vm_capacity.scratch_bytes
      ]
  end

  if Code.ensure_loaded?(Sower.Config) do
    Sower.Config.load()
  end
end

if config_env() == :test do
  config :vm_manager,
    state_directory:
      Path.join(System.tmp_dir!(), "vm-manager-test-#{System.unique_integer([:positive])}")

  if Code.loaded?(Garden.Config) do
    Logger.put_module_level(Garden.Socket, :error)

    Garden.Config.load(
      %{
        endpoint: "http://127.0.0.1:1",
        access_token: "test-token",
        state_directory:
          Path.join(System.tmp_dir!(), "sower_test_#{System.system_time(:millisecond)}"),
        subscriptions: [
          %{name: "test1", seed_name: "test1", seed_type: "nixos"},
          %{name: "test1", seed_name: "test1", seed_type: "home-manager"}
        ]
      },
      skip_config_file: true
    )
  end

  if Code.loaded?(SowerCli.Config) do
    SowerCli.Config.load(skip_config_file: true)
  end
end

if config_env() in [:dev, :test] do
  config :garden, Garden.Socket, Application.get_env(:garden, Garden.Socket, [])
end
