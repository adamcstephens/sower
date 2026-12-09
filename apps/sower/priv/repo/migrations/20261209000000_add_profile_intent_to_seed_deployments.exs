defmodule Sower.Repo.Migrations.AddProfileIntentToSeedDeployments do
  use Ecto.Migration

  def change do
    alter table(:seed_deployment) do
      add :subscription_sid, :string
      add :subscription_trigger, :string
      add :subscription_action, :string
    end
  end
end
