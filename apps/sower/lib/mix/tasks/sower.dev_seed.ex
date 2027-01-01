if Mix.env() == :dev do
  defmodule Mix.Tasks.Sower.DevSeed do
    use Mix.Task

    @shortdoc "Populate the local development database with demo data"
    @requirements ["app.config"]

    @impl Mix.Task
    def run([]) do
      {:ok, {:ok, _user}, _apps} =
        Ecto.Migrator.with_repo(Sower.Repo, fn _repo -> Sower.Repo.Seeds.Demo.run() end)

      Mix.shell().info("Demo data ready. Sign in as #{Sower.Accounts.DevUser.email()}.")
    end
  end
end
