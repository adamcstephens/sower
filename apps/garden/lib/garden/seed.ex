defmodule Garden.Seed do
  @moduledoc """
  Activates NixOS and home-manager seeds via the activator. Package and devshell
  subscriptions use native Nix generations owned by the garden.
  """

  alias Garden.Profile
  alias SowerClient.Orchestration.Subscription
  alias SowerClient.{Activator, Seed}

  require Logger

  @default_socket_path "/run/sower-activator/activator.sock"

  def activate(seed, mode \\ "switch", on_output \\ fn _line -> :ok end)

  def activate(%Seed{seed_type: "home-manager"} = seed, _mode, on_output) do
    run_activation("home-manager", seed.artifact, [tags: seed.tags], on_output)
  end

  def activate(%Seed{seed_type: "nixos"} = seed, mode, on_output) do
    run_activation("nixos", seed.artifact, [mode: mode], on_output)
  end

  def profile_artifact?(path) when is_binary(path) do
    Regex.match?(~r/\A\/nix\/store\/[0-9abcdfghijklmnpqrsvwxyz]{32}-[A-Za-z0-9+._?=-]+\z/, path) and
      not String.ends_with?(path, ".drv")
  end

  def profile_artifact?(_), do: false

  def activate_profile(
        %Seed{} = seed,
        %Subscription{} = subscription,
        %SowerClient.Config{} = config,
        on_output
      )
      when seed.seed_type in ["package", "devshell"] do
    with true <- profile_artifact?(seed.artifact),
         {:ok, profile} <- Profile.subscription_path(subscription, config.profiles_directory) do
      if Application.get_env(:garden, :enable_activation, true) do
        :global.trans(
          {{__MODULE__, profile}, self()},
          fn ->
            switch_profile(profile, seed, on_output)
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

  defp switch_profile(profile, %Seed{} = seed, on_output) do
    case File.mkdir_p(Path.dirname(profile)) do
      :ok ->
        run_command("nix-env", ["--profile", profile, "--set", seed.artifact], on_output)

      {:error, reason} ->
        {:error, :mkdir, ["Cannot create profile directory: #{:file.format_error(reason)}"]}
    end
  end

  defp run_command(executable, args, on_output) do
    {output, code} = System.cmd(executable, args, stderr_to_stdout: true)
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
