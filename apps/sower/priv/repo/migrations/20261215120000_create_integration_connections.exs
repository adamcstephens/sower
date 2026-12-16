defmodule Sower.Repo.Migrations.CreateIntegrationConnections do
  use Ecto.Migration

  def change do
    create table(:integration_connections) do
      add(:sid, :string, null: false)
      add(:org_id, references(:organizations, column: :org_id, type: :uuid), null: false)
      add(:name, :string, null: false)
      add(:provider, :string, null: false)
      add(:base_url, :text, null: false)
      add(:api_key, :binary, null: false)

      timestamps()
    end

    create(unique_index(:integration_connections, [:org_id, :sid]))
  end
end
