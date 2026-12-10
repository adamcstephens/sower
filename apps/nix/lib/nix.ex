defmodule Nix do
  @moduledoc """
  Entry points for Nix evaluation, builds, and store path inspection.
  """

  defdelegate eval(target, opts \\ []), to: Nix.Eval, as: :run
  defdelegate eval!(target, opts \\ []), to: Nix.Eval, as: :run!

  defdelegate build(target, opts \\ []), to: Nix.Build, as: :run
  defdelegate build!(target, opts \\ []), to: Nix.Build, as: :run!

  @doc "Checks the syntax of a top-level Nix store path without accessing the store."
  def store_path?(path) when is_binary(path) do
    Regex.match?(~r/\A\/nix\/store\/[0-9abcdfghijklmnpqrsvwxyz]{32}-[A-Za-z0-9+._?=-]+\z/, path)
  end

  def store_path?(_), do: false

  @doc "Checks whether a path is a Nix store path ending in .drv."
  def store_derivation?(path) when is_binary(path) do
    String.ends_with?(path, ".drv") and store_path?(path)
  end

  def store_derivation?(_), do: false

  def narhash_from_path(path) do
    path |> Path.split() |> List.last() |> String.split("-") |> List.first()
  end
end
