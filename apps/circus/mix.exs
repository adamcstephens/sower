defmodule Circus.MixProject do
  use Mix.Project

  def project do
    [
      app: :circus,
      version: "0.1.0",
      build_path: "../../_build",
      config_path: "./config/config.exs",
      deps_path: "../../deps",
      lockfile: "../../mix.lock",
      elixir: "~> 1.18",
      deps: deps()
    ]
  end

  defp deps do
    [
      {:jason, "~> 1.0"},
      {:req, "~> 0.6"},
      {:typedstruct, "~> 0.6", runtime: false}
    ]
  end
end
