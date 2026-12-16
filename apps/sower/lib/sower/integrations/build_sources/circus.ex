defmodule Sower.Integrations.BuildSources.Circus do
  @moduledoc """
  Opens a Circus client from the current organization's stored endpoint and
  credential. Use the client for the current operation only, not as UI state.
  """

  import Ecto.Query

  alias Sower.Integrations.Connection
  alias Sower.Repo

  def client(%Connection{} = connection) do
    query =
      from c in Connection.current(connection),
        where: c.provider == :circus,
        select: {c.base_url, c.api_key}

    case Repo.one(query) do
      nil -> {:error, :not_found}
      {url, key} -> {:ok, Elixir.Circus.new(base_url: url, api_key: key)}
    end
  end

  def test_connection(%Connection{} = connection) do
    with {:ok, client} <- client(connection),
         {:ok, _page} <- Elixir.Circus.list_projects(client, limit: 1) do
      :ok
    else
      {:error, reason} -> {:error, reason}
    end
  end
end
