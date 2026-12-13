defmodule Sower.Workers.CleanupTokens do
  @moduledoc "Deletes inactive Boruta tokens on the hourly Oban schedule."

  use Oban.Worker, queue: :default, max_attempts: 3

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    Boruta.Ecto.Admin.Tokens.delete_inactive_tokens()
    :ok
  end
end
