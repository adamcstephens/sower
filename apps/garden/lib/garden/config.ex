defmodule Garden.Config do
  @moduledoc """
  Loads garden configuration and stores WebSocket settings in application config.
  Garden requires a server endpoint and access token, not a live connection.

  Proxy routing is resolved at boot or explicit configuration reload. Reconnects
  reuse those settings; malformed proxy configuration fails loading without
  exposing credentials or replacing the stored socket settings.
  Subscription retention schedules are local and validated against physical profile targets.
  """

  require Logger
  require SowerClient.Seed

  alias Crontab.CronExpression.Parser
  alias Garden.Profile
  alias SowerClient.Orchestration.Subscription

  @app :garden

  def get do
    Application.get_env(@app, :config)
  end

  def load(config_map \\ %{}, opts \\ []) do
    cfg =
      SowerClient.Config.load(
        overrides: config_map,
        skip_config_file: Keyword.get(opts, :skip_config_file, false)
      )

    validate_required!(cfg)

    case retention_jobs(cfg) do
      {:ok, _jobs} -> :ok
      {:error, reason} -> raise ArgumentError, reason
    end

    configure_socket!(cfg)

    Application.put_env(@app, :config, cfg)
    cfg
  end

  def reload do
    Application.put_env(:garden, :config, load(%{}))
    Application.stop(:garden)
    Application.start(:garden)
  end

  @doc "Returns the union of explicit cron schedules for each local retention target."
  def retention_jobs(%SowerClient.Config{} = config) do
    config.subscriptions
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, %{}}, fn {sub, index}, {:ok, profiles} ->
      case Map.fetch(config.retention, Integer.to_string(index)) do
        :error ->
          {:cont, {:ok, profiles}}

        {:ok, policy} ->
          with {:ok, target} <- retention_target(sub, config),
               {:ok, schedule} <- retention_schedule(policy.schedule),
               {:ok, profiles} <- add_retention_schedule(profiles, target, policy, schedule) do
            {:cont, {:ok, profiles}}
          else
            {:error, reason} -> {:halt, {:error, "#{sub.name}: #{reason}"}}
          end
      end
    end)
    |> case do
      {:ok, profiles} ->
        jobs =
          for {target, {count, schedules}} <- profiles, schedule <- schedules do
            {target, count, schedule}
          end

        {:ok, Enum.sort(jobs)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp retention_target(%Subscription{seed_type: "nixos"}, %SowerClient.Config{}),
    do: {:ok, :nixos}

  defp retention_target(
         %Subscription{seed_type: "home-manager"} = sub,
         %SowerClient.Config{} = config
       ) do
    usernames = for %{key: "username", op: "eq", value: value} <- sub.rules, uniq: true, do: value

    case {config.systemd_scope, usernames} do
      {"system", [username]} when is_binary(username) and username != "" ->
        {:ok, {:home_manager, username}}

      {"user", []} ->
        {:ok, {:home_manager, nil}}

      {"user", [username]} when is_binary(username) and username != "" ->
        if username == Profile.get_username!() do
          {:ok, {:home_manager, nil}}
        else
          {:error, "home-manager retention can only target the current user in a user garden"}
        end

      _ ->
        {:error, "home-manager retention requires one unambiguous username equality rule"}
    end
  end

  defp retention_target(%Subscription{seed_type: type} = sub, %SowerClient.Config{} = config)
       when SowerClient.Seed.profile_type?(type) do
    case Profile.subscription_path(sub, config.profiles_directory) do
      {:ok, path} -> {:ok, {:managed, Path.expand(path)}}
      {:error, :invalid_subscription_name} -> {:error, "invalid profile subscription name"}
    end
  end

  defp retention_schedule(schedule) do
    fields = String.split(schedule)
    cron = Enum.join(fields, " ")

    with 5 <- length(fields),
         false <- String.starts_with?(cron, "@"),
         false <- String.contains?(cron, "/-"),
         {:ok, _} <- Parser.parse(cron) do
      {:ok, cron}
    else
      _ -> {:error, "retention.schedule must be a valid five-field cron expression"}
    end
  rescue
    # Crontab can raise instead of returning an error for malformed cron tokens.
    _ in [MatchError, WithClauseError] ->
      {:error, "retention.schedule must be a valid five-field cron expression"}
  end

  defp add_retention_schedule(profiles, target, policy, schedule) do
    case Map.fetch(profiles, target) do
      :error ->
        {:ok, Map.put(profiles, target, {policy.keep_generations, MapSet.new([schedule])})}

      {:ok, {count, schedules}} when count == policy.keep_generations ->
        {:ok, Map.put(profiles, target, {count, MapSet.put(schedules, schedule)})}

      {:ok, _} ->
        {:error, "conflicting retention.keep_generations for profile #{inspect(target)}"}
    end
  end

  defp validate_required!(%SowerClient.Config{} = config) do
    errors =
      if String.trim(config.endpoint || "") == "", do: ["endpoint is required"], else: []

    errors =
      if is_nil(config.access_token) do
        ["access_token is required" | errors]
      else
        errors
      end

    case errors do
      [] ->
        :ok

      _ ->
        Logger.error(msg: "Configuration validation failed", errors: errors)
        Kernel.exit(1)
    end
  end

  defp configure_socket!(%SowerClient.Config{} = config) do
    uri = URI.parse(config.endpoint)

    uri =
      Map.put(uri, :scheme, String.replace(uri.scheme, "http", "ws"))
      |> Map.put(
        :path,
        case uri.path do
          nil ->
            "/garden/websocket"

          p when is_binary(p) ->
            if String.ends_with?(p, "garden/websocket") do
              p
            else
              p <> "/garden/websocket"
            end
        end
      )

    socket_config =
      Application.get_env(@app, Garden.Socket, [])
      |> Keyword.put(:uri, uri)
      |> Keyword.put(:reconnect_after_msec, Garden.Socket.Lifecycle.default_backoff())

    mint_opts =
      socket_config
      |> Keyword.get(:mint_opts, [])
      |> Keyword.put_new(:protocols, [:http1])

    case SowerClient.Proxy.mint_options(uri, mint_opts) do
      {:ok, mint_opts} ->
        Application.put_env(
          @app,
          Garden.Socket,
          Keyword.put(socket_config, :mint_opts, mint_opts)
        )

      {:error, error} ->
        raise error
    end
  end
end
