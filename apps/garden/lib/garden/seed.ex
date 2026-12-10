defmodule Garden.Seed do
  @moduledoc """
  Activates NixOS and home-manager seeds via the activator. Subscription profiles
  use native Nix generations owned by the garden; service unit actions come only
  from local configuration. Optional generation retention runs after activation
  and any service actions succeed, without changing the deployment result.
  """

  alias Garden.Profile
  alias SowerClient.Orchestration.Subscription
  alias SowerClient.{Activator, Seed}

  require Logger
  require Seed

  @default_socket_path "/run/sower-activator/activator.sock"

  def activate(seed, mode \\ "switch", on_output \\ fn _line -> :ok end, keep \\ nil)

  def activate(%Seed{seed_type: "home-manager"} = seed, _mode, on_output, keep) do
    run_activation(
      "home-manager",
      seed.artifact,
      [tags: seed.tags, keep_generations: keep],
      on_output
    )
  end

  def activate(%Seed{seed_type: "nixos"} = seed, mode, on_output, keep) do
    run_activation("nixos", seed.artifact, [mode: mode, keep_generations: keep], on_output)
  end

  def profile_artifact?(path) do
    Nix.store_path?(path) and not Nix.store_derivation?(path)
  end

  def activate_profile(
        %Seed{} = seed,
        %Subscription{} = subscription,
        %SowerClient.Config{} = config,
        on_output,
        cmd \\ &System.cmd/3
      )
      when Seed.profile_type?(seed.seed_type) do
    with true <- profile_artifact?(seed.artifact),
         {:ok, profile} <- Profile.subscription_path(subscription, config.profiles_directory) do
      profile = Path.expand(profile)

      if Application.get_env(:garden, :enable_activation, true) do
        :global.trans(
          {{__MODULE__, profile}, self()},
          fn ->
            with {:ok, output} <-
                   switch_profile(profile, seed, subscription, config, on_output, cmd) do
              keep = Map.get(config.retention, subscription.name)
              {:ok, prune_profile(profile, keep, output, on_output, cmd)}
            else
              {:error, _, _} = error -> error
            end
          end,
          [node()]
        )
      else
        {:ok, ["noop"]}
      end
    else
      false -> {:error, :invalid_store_path}
      {:error, _} = error -> error
    end
  end

  defp switch_profile(
         profile,
         %Seed{} = seed,
         %Subscription{} = sub,
         %SowerClient.Config{} = config,
         on_output,
         cmd
       ) do
    with :ok <- File.mkdir_p(Path.dirname(profile)),
         {:ok, installed} <-
           run_command("nix-env", ["--profile", profile, "--set", seed.artifact], on_output, cmd) do
      units = Map.get(config.restart_units, sub.name, [])

      if seed.seed_type == "service" and units != [] do
        scope = if config.systemd_scope == "user", do: ["--user"], else: []
        reload_units(units, scope, installed, on_output, cmd)
      else
        {:ok, installed}
      end
    else
      {:error, reason} ->
        {:error, :mkdir, ["Cannot create profile directory: #{:file.format_error(reason)}"]}

      {:error, _, _} = error ->
        error
    end
  end

  defp prune_profile(_profile, nil, output, _on_output, _cmd), do: output

  defp prune_profile(profile, keep, output, on_output, cmd) do
    with {:ok, selected} <- File.read_link(profile),
         {:ok, generations} <- Nix.Profile.generations(profile),
         selected_link = Path.expand(selected, Path.dirname(profile)),
         true <- Enum.any?(generations, &(&1.link == selected_link)) do
      stale =
        generations
        |> Enum.reject(&(&1.link == selected_link))
        |> Enum.map(fn gen ->
          {id, "-link"} = gen.link |> String.replace_prefix(profile <> "-", "") |> Integer.parse()
          id
        end)
        |> Enum.sort(:desc)
        |> Enum.drop(keep - 1)
        |> Enum.map(&Integer.to_string/1)

      case stale do
        [] ->
          output

        ids ->
          args = ["--profile", profile, "--delete-generations" | ids]

          case run_command("nix-env", args, on_output, cmd) do
            {:ok, lines} ->
              output ++ lines

            {:error, _, lines} ->
              retention_warning(profile, Enum.join(lines, "; "), output, on_output)
          end
      end
    else
      false -> retention_warning(profile, "selected generation not found", output, on_output)
      {:error, reason} -> retention_warning(profile, inspect(reason), output, on_output)
    end
  rescue
    e in [ArgumentError, SystemLimitError] ->
      retention_warning(profile, Exception.message(e), output, on_output)
  end

  defp retention_warning(profile, reason, output, on_output) do
    Logger.warning(msg: "Generation retention failed", profile: profile, reason: reason)
    line = "Warning: generation retention failed for #{profile}: #{reason}"
    on_output.(line)
    output ++ [line]
  end

  defp reload_units(units, scope, installed, on_output, cmd) do
    # Bulk systemctl uses EnqueueUnitJobMany instead of the unit-authorized D-Bus method.
    {outputs, failure} =
      Enum.map_reduce(units, nil, fn unit, failure ->
        args = scope ++ ["try-reload-or-restart", "--", unit]

        case run_command("systemctl", args, on_output, cmd) do
          {:ok, lines} ->
            {lines, failure}

          {:error, code, lines} ->
            {["Profile installed; service reload/restart failed for #{unit}" | lines],
             failure || code}
        end
      end)

    lines = Enum.concat([installed | outputs])
    if failure, do: {:error, failure, lines}, else: {:ok, lines}
  end

  defp run_command(executable, args, on_output, cmd) do
    {output, code} = cmd.(executable, args, stderr_to_stdout: true)
    lines = String.split(output, "\n", trim: true)
    Enum.each(lines, on_output)

    case code do
      0 -> {:ok, lines}
      _ -> {:error, code, ["#{executable} exited with status #{code}" | lines]}
    end
  rescue
    e in ErlangError -> {:error, :exec, ["Cannot run #{executable}: #{Exception.message(e)}"]}
  end

  defp run_activation(type, path, opts, output_fun) do
    if Application.get_env(:garden, :enable_activation, true) do
      socket_path = Application.get_env(:garden, :activator_socket, @default_socket_path)

      on_output = fn line ->
        Logger.debug(activator_output: line)
        output_fun.(line)
      end

      opts =
        opts
        |> Keyword.put(:socket_path, socket_path)
        |> Keyword.put(:on_output, on_output)

      case Activator.activate(type, path, opts) do
        {:ok, output} ->
          {:ok, output}

        {:error, code, output} when is_integer(code) ->
          Logger.error(msg: "Failed to activate", output: output, return_code: code)
          {:error, code, output}

        {:error, reason} ->
          Logger.error(msg: "Failed to activate", reason: reason)
          {:error, reason}
      end
    else
      Logger.debug(msg: "Activation run in noop", type: type, path: path, opts: opts)
      {:ok, ["noop"]}
    end
  end
end
