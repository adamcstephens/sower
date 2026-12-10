defmodule Sower.Orchestration.PendingDeploymentsTest do
  use Sower.DataCase, async: true

  alias Sower.Orchestration.Deployment

  import Sower.AccountsFixtures
  import Sower.OrchestrationFixtures
  import Sower.SeedFixtures

  setup do
    org = organization_fixture()
    Repo.put_org_id(org.org_id)
    %{garden: garden_fixture()}
  end

  test "returns each newest tag-matching seed once, scoped to the garden", %{garden: garden} do
    attrs = %{name: "host", tags: [%{key: "branch", value: "main"}]}
    seed_fixture(attrs)
    latest = seed_fixture(attrs)
    seed_fixture(%{name: "host", tags: [%{key: "branch", value: "dev"}]})
    seed_fixture(%{name: "host", seed_type: "home-manager", tags: attrs.tags})

    for name <- ["system", "duplicate"] do
      subscription_fixture(%{
        garden_id: garden.id,
        name: name,
        seed_name: "host",
        seed_type: "nixos",
        rules: [%{key: "branch", op: :eq, value: "main"}]
      })
    end

    subscription_fixture(%{garden_id: garden.id, seed_name: "missing", seed_type: "nixos"})
    other_garden = garden_fixture(%{sid: SowerClient.Sid.generate("grdn")})
    other_seed = seed_fixture(%{name: "other-host"})

    subscription_fixture(%{
      garden_id: other_garden.id,
      seed_name: other_seed.name,
      seed_type: other_seed.seed_type
    })

    assert Enum.map(Deployment.pending_seeds(garden), & &1.sid) == [latest.sid]
    assert Enum.map(Deployment.pending_seeds(other_garden), & &1.sid) == [other_seed.sid]
    assert Repo.aggregate(Deployment, :count) == 0

    SowerWeb.Endpoint.subscribe("garden:#{garden.sid}")

    request =
      SowerClient.Orchestration.DeploymentRequest.cast!(%{
        request_id: SowerClient.Sid.generate("req"),
        subscription_sids: []
      })

    assert {:ok, _, _} = Deployment.handle_deployment_request(request, garden)
    latest_sid = latest.sid

    assert_receive %Phoenix.Socket.Broadcast{
      event: "deployment",
      payload: %{
        seed_deployments: [
          %{seed: %{sid: ^latest_sid}, subscription_trigger: "manual", action: nil}
        ]
      }
    }
  end

  for type <- ["nixos", "home-manager"] do
    test "#{type} retains the selected subscription on retry without changing seed-only dedup", %{
      garden: garden
    } do
      seed = seed_fixture(%{seed_type: unquote(type)})
      attrs = %{garden_id: garden.id, seed_name: seed.name, seed_type: seed.seed_type}
      sibling = subscription_fixture(Map.put(attrs, :name, "sibling"))
      selected = subscription_fixture(Map.put(attrs, :name, "selected"))
      sid = selected.sid

      request =
        SowerClient.Orchestration.DeploymentRequest.cast!(%{
          request_id: SowerClient.Sid.generate("req"),
          subscription_sids: [sid],
          subscription_trigger: "scheduled"
        })

      assert {:ok, fresh} = Deployment.request_deployment(request)

      assert [%{subscription_sid: ^sid, subscription_trigger: "scheduled", action: nil}] =
               fresh.seed_deployments

      assert {:ok, %{skipped: true}} =
               Deployment.request_deployment(%{request | subscription_sids: [sibling.sid]})

      assert Deployment.pending_seeds(garden) == []
      deployment = Deployment.get_deployment_sid!(fresh.sid)

      assert deployment.content_hash ==
               Base.encode16(:crypto.hash(:sha256, to_string(seed.id)), case: :lower)

      assert {:ok, finished} =
               Deployment.update_deployment(deployment, %{state: :completed, result: :success})

      SowerWeb.Endpoint.subscribe("garden:#{garden.sid}")
      user = user_fixture(%{org_id: garden.org_id})
      assert {:ok, retry} = Deployment.retry_deployment(finished, user.id)
      retry_sid = retry.sid

      assert_receive %Phoenix.Socket.Broadcast{
        event: "deployment",
        payload: %{
          sid: ^retry_sid,
          seed_deployments: [
            %{subscription_sid: ^sid, subscription_trigger: "scheduled", action: nil}
          ]
        }
      }
    end
  end

  test "matches non-force deduplication across deployment states without changing history", %{
    garden: garden
  } do
    seed = seed_fixture()

    subscription =
      subscription_fixture(%{
        garden_id: garden.id,
        seed_name: seed.name,
        seed_type: seed.seed_type
      })

    request =
      SowerClient.Orchestration.DeploymentRequest.cast!(%{
        request_id: SowerClient.Sid.generate("req"),
        subscription_sids: [subscription.sid]
      })

    assert {:ok, dispatched} = Deployment.request_deployment(request)
    deployment = Deployment.get_deployment_sid!(dispatched.sid)
    other_garden = garden_fixture(%{sid: SowerClient.Sid.generate("grdn")})

    subscription_fixture(%{
      garden_id: other_garden.id,
      seed_name: seed.name,
      seed_type: seed.seed_type
    })

    assert Enum.map(Deployment.pending_seeds(other_garden), & &1.sid) == [seed.sid]

    for attrs <- [
          %{state: :created, result: nil},
          %{state: :dispatched, result: nil},
          %{state: :acknowledged, result: nil},
          %{state: :completed, result: :success}
        ] do
      {:ok, updated} = Deployment.update_deployment(deployment, attrs)
      before = Repo.get!(Deployment, updated.id)
      assert Deployment.pending_seeds(garden) == []
      assert Repo.get!(Deployment, updated.id) == before
    end

    {:ok, _failed} =
      Deployment.update_deployment(deployment, %{state: :completed, result: :failure})

    before = Repo.all(Deployment)

    assert Enum.map(Deployment.pending_seeds(garden), & &1.sid) == [seed.sid]
    assert Repo.all(Deployment) == before
  end

  test "successful multi-seed deployments keep every member current", %{garden: garden} do
    seeds = for name <- ["host-a", "host-b"], do: seed_fixture(%{name: name})

    subscriptions =
      Enum.map(seeds, fn seed ->
        subscription_fixture(%{
          garden_id: garden.id,
          seed_name: seed.name,
          seed_type: seed.seed_type
        })
      end)

    request =
      SowerClient.Orchestration.DeploymentRequest.cast!(%{
        request_id: SowerClient.Sid.generate("req"),
        subscription_sids: Enum.map(subscriptions, & &1.sid)
      })

    assert {:ok, dispatched} = Deployment.request_deployment(request)
    deployment = Deployment.get_deployment_sid!(dispatched.sid)

    assert {:ok, _} =
             Deployment.update_deployment(deployment, %{state: :completed, result: :success})

    assert Deployment.pending_seeds(garden) == []

    assert {:ok, :no_pending} =
             Deployment.handle_deployment_request(
               %{request | subscription_sids: [], force: true},
               garden
             )
  end

  test "partial success keeps successful seeds current and failed seeds pending", %{
    garden: garden
  } do
    seeds = for name <- ["successful", "failed"], do: seed_fixture(%{name: name})

    subscriptions =
      Enum.map(seeds, fn seed ->
        subscription_fixture(%{
          garden_id: garden.id,
          seed_name: seed.name,
          seed_type: seed.seed_type
        })
      end)

    request =
      SowerClient.Orchestration.DeploymentRequest.cast!(%{
        request_id: SowerClient.Sid.generate("req"),
        subscription_sids: Enum.map(subscriptions, & &1.sid)
      })

    assert {:ok, dispatched} = Deployment.request_deployment(request)
    deployment = Deployment.get_deployment_sid!(dispatched.sid)

    for {seed, result} <- Enum.zip(seeds, [:success, :failure]) do
      assert {:ok, %{}} =
               Sower.Orchestration.SeedDeployment.record_seed_result(
                 %SowerClient.Orchestration.SeedDeploymentResult{
                   deployment_sid: deployment.sid,
                   seed_sid: seed.sid,
                   result: result
                 },
                 garden
               )
    end

    assert {:ok, _} =
             Deployment.update_deployment(deployment, %{state: :completed, result: :partial})

    assert Enum.map(Deployment.pending_seeds(garden), & &1.sid) == [List.last(seeds).sid]
  end
end
