defmodule Sower.MixProject do
  use Mix.Project

  def project do
    [
      aliases: aliases(),
      app: :sower,
      build_path: "../../_build",
      config_path: "../../config/config.exs",
      deps: deps(),
      deps_path: "../../deps",
      elixir: "~> 1.18",
      elixirc_options: [warnings_as_errors: Mix.env() == :prod],
      elixirc_paths: elixirc_paths(Mix.env()),
      lockfile: "../../mix.lock",
      start_permanent: Mix.env() == :prod,
      version: String.trim(File.read!(Path.expand("../../VERSION", __DIR__)))
    ]
  end

  def application do
    [
      extra_applications: [:logger, :runtime_tools],
      mod: {Sower.Application, []}
    ]
  end

  defp deps do
    [
      # override can be removed after https://github.com/dwyl/fields/commit/cf593f95a733a207ca10b1cf2698dde9f176083a is in a release
      {:argon2_elixir, "~> 5.0.0", override: true},
      {:bandit, "~> 1.0"},
      {:boruta, "~> 2.3"},
      {:circus, in_umbrella: true},
      {:fields, "~> 2.12"},
      {:cuid2_ex, "~> 0.2.0"},
      {:oban, "~> 2.21"},
      {:ecto_sql, "~> 3.11"},
      {:esbuild, "~> 0.8", runtime: Mix.env() == :dev},
      {:open_api_spex, "~> 3.22"},
      {:ex_aws, "~> 2.6"},
      {:ex_aws_s3, "~> 2.5"},
      {:flop, "~> 0.26"},
      {:flop_phoenix, "~> 0.25"},
      {:finch, "~> 0.13"},
      {:floki, ">= 0.30.0", only: :test},
      {:lazy_html, ">= 0.1.0", only: :test},
      {:gettext, "~> 1.0"},
      {:jason, "~> 1.2"},
      {:joken, "~> 2.8.0"},
      {:libcluster_consul, "~> 1.3"},
      {:live_debugger, "~> 1.0", only: :dev},
      {:mime, "~> 2.0.6"},
      {:mix_test_watch, "~> 1.0", only: [:dev, :test], runtime: false},
      {:nix, in_umbrella: true},
      {:owl, "~> 0.13", override: true},
      {:permit, "~> 0.4.0"},
      {:permit_ecto, "~> 0.3.0"},
      {:phoenix, "~> 1.8.0"},
      {:phoenix_ecto, "~> 4.4"},
      {:phoenix_html, "~> 4.1"},
      {:phoenix_live_dashboard, "~> 0.9.0"},
      {:phoenix_live_reload, "~> 1.2", only: :dev},
      {:phoenix_live_view, "~> 1.2"},
      {:postgrex, ">= 0.0.0"},
      {:quantum, "~> 3.0"},
      {:req, "~> 0.6"},
      {:shortuuid, "~> 4.0"},
      {:sower_client, in_umbrella: true},
      {:sweet_xml, "~> 0.7.5"},
      {:systemd,
       github: "hauleth/erlang-systemd", ref: "62723b2a99afca491cc5c8f15c7f72d108e84f4b"},
      {:tailwind, "~> 0.5.0", runtime: Mix.env() == :dev},
      {:telemetry_metrics, "~> 1.2.0"},
      {:telemetry_poller, "~> 1.1"},
      {:tidewave, "~> 0.5", only: :dev},
      {:ueberauth, "~> 0.10"},
      {:ueberauth_oidcc, "~> 0.3"},
      {:uuidv7, "~> 1.0.0"},
      {:zoneinfo, "~> 0.1.8"}
    ]
  end

  defp aliases do
    [
      setup: ["deps.get", "ecto.setup", "assets.setup", "assets.build"],
      "ecto.setup": [
        "ecto.create",
        "ecto.migrate",
        "run #{Path.expand("priv/repo/seeds.exs", __DIR__)}"
      ],
      "ecto.reset": ["ecto.drop", "ecto.setup"],
      test: ["ecto.create --quiet", "ecto.migrate --quiet", "test"],
      "assets.setup": ["tailwind.install --if-missing", "esbuild.install --if-missing"],
      "assets.build": [
        "tailwind sower",
        "esbuild sower"
      ],
      "assets.deploy": [
        "tailwind sower --minify",
        "esbuild sower --minify",
        "phx.digest"
      ]
    ]
  end

  # Specifies which paths to compile per environment.
  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]
end
