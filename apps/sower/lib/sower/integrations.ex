defmodule Sower.Integrations do
  @moduledoc """
  Manages connections for the current Sower.Repo organization. Mutations
  lock the scoped row so a concurrent URL change cannot retarget a key.
  """

  import Ecto.Query

  alias Ecto.Changeset
  alias Sower.Integrations.Connection
  alias Sower.Repo

  # Ecto SQL logs and emits plaintext cast parameters even for redacted fields.
  @secret_write [log: false, telemetry_event: nil]

  def list_connections do
    Repo.all(from c in Connection, order_by: [c.name, c.id])
  end

  def get_connection_sid(sid), do: Repo.get_by(Connection, sid: sid)

  def change_connection(%Connection{} = connection, attrs \\ %{}) do
    Connection.changeset(connection, attrs)
  end

  def create_connection(attrs) do
    %Connection{org_id: Repo.get_org_id()}
    |> change_connection(attrs)
    |> Changeset.validate_required(:org_id)
    |> Repo.insert(@secret_write)
    |> redact_key()
  end

  def update_connection(%Connection{} = connection, attrs) do
    with_current(connection, fn current ->
      current
      |> change_connection(attrs)
      |> Repo.update(@secret_write)
      |> redact_key()
    end)
  end

  def delete_connection(%Connection{} = connection) do
    with_current(connection, &Repo.delete/1)
  end

  defp with_current(%Connection{} = connection, fun) do
    Repo.transact(fn ->
      case Repo.one(lock(Connection.current(connection), "FOR UPDATE")) do
        nil ->
          changeset = Changeset.change(connection)
          {:error, Changeset.add_error(changeset, :base_url, "connection changed or was removed")}

        current ->
          fun.(current)
      end
    end)
  end

  defp redact_key({:ok, connection}), do: {:ok, %{connection | api_key: nil}}

  defp redact_key({:error, changeset}) do
    changeset = Changeset.delete_change(changeset, :api_key)
    {:error, %{changeset | params: Map.delete(changeset.params, "api_key")}}
  end
end
