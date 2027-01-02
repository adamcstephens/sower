defmodule Sower.DevSeedTest do
  use Sower.DataCase, async: true
  use Oban.Testing, repo: Sower.Repo

  alias Sower.Accounts.DevUser
  alias Sower.Orchestration.{Deployment, Garden, Seed, Subscription}
  alias Sower.Repo.Seeds.Demo

  test "seeds linked demo data for the default login without dispatching jobs" do
    assert {:ok, user} = Demo.run()
    assert {:ok, %{id: id}} = DevUser.find_or_create()
    assert user.id == id

    assert {:ok, %{id: ^id}} = Demo.run()
    assert Repo.aggregate(Garden, :count) == 3
    assert Repo.aggregate(Seed, :count) == 3
    assert Repo.aggregate(Subscription, :count) == 3

    deployments =
      Repo.all(Deployment) |> Repo.preload([:events, :garden, :subscriptions, seeds: :tags])

    assert Enum.sort(Enum.map(deployments, &{&1.state, &1.result})) == [
             {:acknowledged, nil},
             {:completed, :failure},
             {:completed, :success}
           ]

    for deployment <- deployments do
      assert [%{event: :created, actor_sid: actor_sid}] = deployment.events
      assert actor_sid == user.sid
      assert [subscription] = deployment.subscriptions
      assert [seed] = deployment.seeds
      assert subscription.garden_id == deployment.garden.id
      assert subscription.seed_name == seed.name
      assert Enum.any?(seed.tags, &(&1.key == "channel"))
    end

    refute_enqueued(worker: Sower.Workers.RealtimeDeploy, args: %{org_id: user.org_id})
  end
end
