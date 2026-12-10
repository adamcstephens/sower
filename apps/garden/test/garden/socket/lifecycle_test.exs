defmodule Garden.Socket.LifecycleTest do
  use ExUnit.Case, async: true

  alias Garden.Socket.Lifecycle

  alias SowerClient.Orchestration.DeploymentRequest
  alias SowerClient.Orchestration.Deployment
  alias SowerClient.Orchestration.GardenSeedsReport
  alias SowerClient.Orchestration.Subscription

  describe "build_deployment_request/2" do
    test "builds request with subscription sid" do
      {:ok, %DeploymentRequest{} = request} = Lifecycle.build_deployment_request("sub_123", false)

      assert request.subscription_sids == ["sub_123"]
      assert request.request_id != nil
    end

    test "sets force flag when true" do
      {:ok, %DeploymentRequest{} = request} = Lifecycle.build_deployment_request("sub_123", true)

      assert request.force == true
    end

    test "omits force flag when false" do
      {:ok, %DeploymentRequest{} = request} = Lifecycle.build_deployment_request("sub_123", false)

      assert request.force == false
    end
  end

  describe "build_seed_report/1" do
    test "returns report when profiles are found" do
      subscriptions = [%{seed_type: "nixos", seed_name: "host", rules: []}]

      report =
        GardenSeedsReport.cast!(%{
          profiles: [%{profile_path: "/nix/var/nix/profiles/system", tags: %{}, generations: []}]
        })

      assert {:report, ^report} =
               Lifecycle.build_seed_report(subscriptions, fn _subs -> report end)
    end

    test "returns no_profiles when subscriptions exist but no profiles found" do
      subscriptions = [%{seed_type: "nixos", seed_name: "host", rules: []}]
      report = GardenSeedsReport.cast!(%{profiles: []})

      assert :no_profiles = Lifecycle.build_seed_report(subscriptions, fn _subs -> report end)
    end

    test "returns report when subscriptions are empty" do
      report = GardenSeedsReport.cast!(%{profiles: []})

      assert {:report, ^report} = Lifecycle.build_seed_report([], fn _subs -> report end)
    end
  end

  test "legacy servers sync existing subscriptions without sending profile subscriptions" do
    host = %Subscription{seed_type: "nixos"}

    subscriptions = [
      host | Enum.map(["package", "service", "devshell"], &%Subscription{seed_type: &1})
    ]

    assert Lifecycle.subscriptions_for_server(subscriptions, []) == [host]

    assert Enum.map(
             Lifecycle.subscriptions_for_server(subscriptions, ["package", "devshell"]),
             & &1.seed_type
           ) ==
             ["nixos", "package", "devshell"]
  end

  describe "merge_subscriptions/2" do
    test "merges server-assigned sids into config subscriptions" do
      config_subs = [
        Subscription.cast!(%{
          name: "host",
          seed_name: "host",
          seed_type: "nixos",
          policy: %{"default" => %{actions: ["activate"], triggers: ["poll_on_connect"]}}
        }),
        Subscription.cast!(%{name: "user", seed_name: "user", seed_type: "home-manager"})
      ]

      registered = [
        %{"name" => "host", "seed_name" => "host", "seed_type" => "nixos", "sid" => "sub_abc"},
        %{
          "name" => "user",
          "seed_name" => "user",
          "seed_type" => "home-manager",
          "sid" => "sub_def"
        }
      ]

      result = Lifecycle.merge_subscriptions(config_subs, registered)

      assert length(result) == 2
      assert Enum.find(result, &(&1.seed_name == "host")).sid == "sub_abc"
      assert Enum.find(result, &(&1.seed_name == "user")).sid == "sub_def"
    end

    test "retention-owning local subscription never receives a sibling's SID" do
      a = %Subscription{name: "a", seed_name: "host", seed_type: "nixos"}
      b = %{a | name: "b"}
      retention = %{"a" => 2}
      a_reply = %{"name" => "a", "seed_name" => "host", "seed_type" => "nixos", "sid" => "sub_a"}
      b_reply = %{a_reply | "name" => "b", "sid" => "sub_b"}

      merged = Lifecycle.merge_subscriptions([a, b], [a_reply, b_reply])
      assert Map.new(merged, &{&1.sid, retention[&1.name]}) == %{"sub_a" => 2, "sub_b" => nil}

      assert Lifecycle.merge_subscriptions([a, b], [b_reply]) == [%{b | sid: "sub_b"}]
      assert Lifecycle.merge_subscriptions([a, b], [%{a_reply | "seed_name" => "other"}]) == []
    end

    test "drops config subscriptions not registered on server" do
      config_subs = [
        Subscription.cast!(%{name: "host", seed_name: "host", seed_type: "nixos"}),
        Subscription.cast!(%{name: "orphan", seed_name: "orphan", seed_type: "nixos"})
      ]

      registered = [
        %{"name" => "host", "seed_name" => "host", "seed_type" => "nixos", "sid" => "sub_abc"}
      ]

      result = Lifecycle.merge_subscriptions(config_subs, registered)

      assert length(result) == 1
      assert hd(result).seed_name == "host"
    end

    test "returns empty list for empty registered" do
      config_subs = [
        Subscription.cast!(%{name: "host", seed_name: "host", seed_type: "nixos"})
      ]

      assert Lifecycle.merge_subscriptions(config_subs, []) == []
    end
  end

  describe "poll_on_connect_subscriptions/1" do
    test "includes subscriptions with poll_on_connect in policy" do
      subs = [
        Subscription.cast!(%{
          name: "host",
          seed_name: "host",
          seed_type: "nixos",
          sid: "sub_1",
          policy: %{
            "default" => %{actions: ["activate"], triggers: ["poll_on_connect"]}
          }
        }),
        Subscription.cast!(%{
          name: "user",
          seed_name: "user",
          seed_type: "home-manager",
          sid: "sub_2",
          policy: %{
            "default" => %{actions: ["activate"], triggers: ["manual"]}
          }
        })
      ]

      result = Lifecycle.poll_on_connect_subscriptions(subs)

      assert length(result) == 1
      assert hd(result).seed_name == "host"
    end

    test "returns empty list when no policy permits poll_on_connect" do
      subs = [
        Subscription.cast!(%{
          name: "host",
          seed_name: "host",
          seed_type: "nixos",
          sid: "sub_1",
          policy: %{
            "default" => %{actions: ["activate"], triggers: ["manual", "scheduled"]}
          }
        })
      ]

      assert Lifecycle.poll_on_connect_subscriptions(subs) == []
    end

    test "default policy includes poll_on_connect" do
      subs = [
        Subscription.cast!(%{name: "host", seed_name: "host", seed_type: "nixos", sid: "sub_1"})
      ]

      assert length(Lifecycle.poll_on_connect_subscriptions(subs)) == 1
    end
  end

  describe "receive_deployment/2" do
    test "enqueues new deployment" do
      deployment = %Deployment{
        sid: "deploy_123",
        request_id: "dr_456",
        seed_deployments: [],
        skipped: false
      }

      assert {:enqueue, active} = Lifecycle.receive_deployment(deployment, %{})
      assert Map.has_key?(active, "deploy_123")
      assert active["deploy_123"].sid == "deploy_123"
    end

    test "returns duplicate for already active deployment" do
      deployment = %Deployment{
        sid: "deploy_123",
        request_id: "dr_456",
        seed_deployments: [],
        skipped: false
      }

      active = %{"deploy_123" => deployment}

      assert :duplicate = Lifecycle.receive_deployment(deployment, active)
    end

    test "returns skipped for skipped deployment" do
      deployment = %Deployment{
        sid: "deploy_123",
        request_id: "dr_456",
        seed_deployments: [],
        skipped: true
      }

      assert :skipped = Lifecycle.receive_deployment(deployment, %{})
    end

    test "allows simultaneous deployments for different sids" do
      d1 = %Deployment{sid: "deploy_1", request_id: "dr_1", seed_deployments: [], skipped: false}
      d2 = %Deployment{sid: "deploy_2", request_id: "dr_2", seed_deployments: [], skipped: false}

      {:enqueue, active} = Lifecycle.receive_deployment(d1, %{})
      {:enqueue, active} = Lifecycle.receive_deployment(d2, active)

      assert map_size(active) == 2
    end
  end

  describe "lookup_deployment/2" do
    test "returns deployment when found" do
      deployment = %Deployment{
        sid: "deploy_123",
        request_id: "dr_456",
        seed_deployments: [],
        skipped: false
      }

      active = %{"deploy_123" => deployment}

      assert {:ok, ^deployment} = Lifecycle.lookup_deployment("deploy_123", active)
    end

    test "returns not_found when missing" do
      assert :not_found = Lifecycle.lookup_deployment("deploy_123", %{})
    end
  end

  describe "complete_deployment/3" do
    test "returns result and removes deployment from active map" do
      deployment = %Deployment{
        sid: "deploy_123",
        request_id: "dr_456",
        seed_deployments: [],
        skipped: false
      }

      active = %{"deploy_123" => deployment}

      assert {:ok, result, updated_active} =
               Lifecycle.complete_deployment("deploy_123", :success, active)

      assert result.request_id == "dr_456"
      assert result.deployment_sid == "deploy_123"
      assert result.result == :success
      assert result.deployed_at != nil
      assert updated_active == %{}
    end

    test "returns not_found when deployment missing" do
      assert :not_found = Lifecycle.complete_deployment("deploy_123", :success, %{})
    end

    test "preserves other deployments in map" do
      d1 = %Deployment{sid: "deploy_1", request_id: "dr_1", seed_deployments: [], skipped: false}
      d2 = %Deployment{sid: "deploy_2", request_id: "dr_2", seed_deployments: [], skipped: false}

      active = %{"deploy_1" => d1, "deploy_2" => d2}

      {:ok, _result, updated_active} = Lifecycle.complete_deployment("deploy_1", :success, active)

      assert map_size(updated_active) == 1
      assert Map.has_key?(updated_active, "deploy_2")
    end
  end

  describe "should_reload?/2" do
    test "takes a pending reload when no deployments are active" do
      take_pending_reload = fn ->
        send(self(), :reload_taken)
        true
      end

      assert Lifecycle.should_reload?(%{}, take_pending_reload)
      assert_received :reload_taken
    end

    test "does not consume a pending reload while a deployment is active" do
      active = %{
        "deploy_1" => %Deployment{
          sid: "deploy_1",
          request_id: "dr_1",
          seed_deployments: [],
          skipped: false
        }
      }

      take_pending_reload = fn ->
        send(self(), :reload_taken)
        true
      end

      refute Lifecycle.should_reload?(active, take_pending_reload)
      refute_received :reload_taken
    end

    test "returns false when no reload is pending" do
      refute Lifecycle.should_reload?(%{}, fn -> false end)
    end
  end
end

defmodule Garden.Socket.Lifecycle.CredentialRejectionTest do
  use ExUnit.Case, async: true

  alias Garden.Socket.Lifecycle

  describe "rejection_action/1" do
    test "awaits the operator on an unknown client" do
      assert :await_operator =
               Lifecycle.rejection_action({:server_rejected, 400, :unknown_client})
    end

    test "retries the existing registration on a bare 400" do
      assert :retry = Lifecycle.rejection_action({:server_rejected, 400, :unclassified})
    end

    test "retries the existing registration on an expired assertion" do
      assert :retry = Lifecycle.rejection_action({:server_rejected, 400, :assertion_expired})
    end

    test "retries the existing registration on a signature mismatch" do
      assert :retry = Lifecycle.rejection_action({:server_rejected, 401, :invalid_signature})
    end

    test "retries on server errors and transport failures" do
      assert :retry = Lifecycle.rejection_action({:server_error, 503})
      assert :retry = Lifecycle.rejection_action({:transport_error, :closed})
    end
  end

  describe "reconnect_delay/2" do
    test "walks the backoff curve and holds at the ceiling" do
      backoff = [200, 1_000, 5_000]

      assert 200 = Lifecycle.reconnect_delay(0, backoff)
      assert 1_000 = Lifecycle.reconnect_delay(1, backoff)
      assert 5_000 = Lifecycle.reconnect_delay(2, backoff)
      assert 5_000 = Lifecycle.reconnect_delay(99, backoff)
    end

    test "the default curve climbs into the minutes" do
      backoff = Lifecycle.default_backoff()

      assert Enum.sort(backoff) == backoff
      assert List.last(backoff) >= 300_000
    end
  end
end
