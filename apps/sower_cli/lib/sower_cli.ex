defmodule SowerCli do
  @moduledoc """
  Sower CLI - Build and deploy Nix flakes.
  """

  @version Path.expand("../../../VERSION", __DIR__) |> File.read!() |> String.trim()

  def main(argv) do
    # start off at warning
    set_log_level(:warning)

    # Load config at startup
    SowerCli.Config.load(config_path_env: "SOWER_CLI_CONFIG")

    Application.get_all_env(:sower_cli)

    case Optimus.parse(config(), argv) do
      {:ok, subcommands, parsed} ->
        # Set log level after all apps have started
        set_log_level(if parsed.flags.debug, do: :debug, else: :error)

        apply_global_overrides(parsed)

        result = run({subcommands, parsed})

        case result do
          {:error, _reason} -> System.halt(1)
          _ -> System.halt(0)
        end

      {:ok, %Optimus.ParseResult{}} ->
        print_usage([])

      :version ->
        IO.puts("sower version #{version()}")
        System.stop(0)

      :help ->
        print_usage([])

      {:help, subcommands} ->
        print_usage(subcommands)

      {:error, errors} ->
        SowerCli.Output.error(errors)
        System.stop(1)

      {:error, subcommands, errors} ->
        SowerCli.Output.error(errors)
        print_usage(subcommands)

        System.stop(1)
    end
  end

  defp print_usage(subcommands) do
    config()
    |> Optimus.Help.help(subcommands, columns())
    |> Enum.map(&IO.puts/1)
  end

  defp run({[:build], %{args: args, flags: flags, options: options}}) do
    SowerCli.Build.run(args.target, flags, options)
  end

  defp run({subcommands, _}) when is_list(subcommands) do
    print_usage(subcommands)
  end

  defp apply_global_overrides(%{options: options}) do
    overrides =
      %{}
      |> maybe_put_override("endpoint", Map.get(options, :endpoint))
      |> maybe_put_override("access_token_file", Map.get(options, :access_token_file))

    SowerCli.Config.load(config_path_env: "SOWER_CLI_CONFIG", overrides: overrides)

    :ok
  end

  defp maybe_put_override(overrides, _key, nil), do: overrides
  defp maybe_put_override(overrides, key, value), do: Map.put(overrides, key, value)

  defp set_log_level(level) do
    Logger.configure(level: level)
    :logger.set_primary_config(:level, level)

    for %{id: id} <- :logger.get_handler_config() do
      :logger.set_handler_config(id, :level, level)
    end
  end

  defp columns() do
    case Optimus.Term.width() do
      {:ok, width} -> width
      _ -> 80
    end
  end

  def config do
    Optimus.new!(
      name: "sower",
      flags: [
        debug: [
          short: "-d",
          long: "--debug",
          help: "Enable debug logging",
          global: true
        ]
      ],
      options: [
        endpoint: [
          short: "-e",
          long: "--endpoint",
          value_name: "URL",
          help: "Server endpoint (SOWER_ENDPOINT=)",
          global: true
        ],
        access_token_file: [
          long: "--access-token-file",
          value_name: "PATH",
          help: "Server access token (SOWER_ACCESS_TOKEN_FILE=)",
          global: true
        ]
      ],
      subcommands: [
        build: [
          name: "build",
          about: "Build derivations from a Nix attribute or flake",
          args: [
            target: [
              value_name: "TARGET",
              help:
                "Path to Nix file or Flake reference (e.g., '.', '.#attr', 'github:owner/repo')",
              required: true
            ]
          ],
          flags: [
            non_authoritative: [
              long: "--non-authoritative",
              help:
                "By default cli builds are 'authoritative' and will rename seeds that match artifacts"
            ],
            eval_only: [
              long: "--eval-only",
              help: "Only evaluate, don't build"
            ],
            push: [
              short: "-p",
              long: "--push",
              help: "Push built paths to cache"
            ],
            seed: [
              short: "-s",
              long: "--seed",
              help:
                "Build and push, then register seed wrappers or an explicit packages.<system>.<name> flake output"
            ],
            use_eval_cache: [
              long: "--use-eval-cache",
              help:
                "Enable evaluation caching. This is disabled by default, unlike standard commands."
            ],
            fail_fast: [
              short: "-f",
              long: "--fail-fast",
              help: "Exit immediately if any step fails (default: continue with successful items)"
            ],
            attr: [
              short: "-A",
              long: "--attr",
              help: "Attribute to evaluate for non-flakes, default is all attributes"
            ]
          ],
          options: [
            cache: [
              short: "-c",
              long: "--cache",
              value_name: "URL",
              help:
                "Cache destination (can be repeated; e.g., 'attic://server:cache', 'ssh://host')",
              required: false,
              multiple: true
            ],
            eval_jobs: [
              long: "--eval-jobs",
              value_name: "N",
              help: "Number of parallel eval workers",
              parser: :integer,
              default: 4
            ],
            build_jobs: [
              short: "-j",
              long: "--build-jobs",
              value_name: "N",
              help: "Number of parallel build workers",
              parser: :integer,
              default: 4
            ],
            tag: [
              short: "-t",
              long: "--tag",
              value_name: "KEY=VALUE",
              help: "Add metadata tag (can be repeated)",
              multiple: true
            ],
            eval_type: [
              long: "--eval-type",
              value_name: "TYPE",
              help: "Evaluation type: auto, flake, or path (default: auto)",
              parser: &parse_nix_type/1,
              default: :auto
            ],
            memory_limit: [
              short: "-m",
              long: "--memory-limit",
              value_name: "MB",
              help: "Memory limit per evaluation in MB (default: 4000)",
              parser: :integer,
              default: 4_000
            ]
          ]
        ]
      ]
    )
  end

  defp version do
    @version
  end

  defp parse_nix_type("auto"), do: {:ok, :auto}
  defp parse_nix_type("flake"), do: {:ok, :flake}
  defp parse_nix_type("path"), do: {:ok, :path}

  defp parse_nix_type(other) do
    {:error, "invalid type '#{other}', expected: auto, flake, or path"}
  end
end
