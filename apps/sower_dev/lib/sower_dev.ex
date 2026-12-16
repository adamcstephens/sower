defmodule SowerDev do
  @moduledoc """
  Helpers for working with Sower's local development services.
  """

  @doc """
  Returns a read-only client for the Circus instance started by `just dev-services`.

  In development IEx sessions, use `Circus.list_projects(circus())`.
  """
  def circus do
    key = Path.expand("../../../.dev-circus-reader", __DIR__) |> File.read!() |> String.trim()
    Circus.new(base_url: System.fetch_env!("CIRCUS_URL"), api_key: key)
  end

  @doc """
  Hello world.

  ## Examples

      iex> SowerDev.hello()
      :world

  """
  def hello do
    :world
  end
end
