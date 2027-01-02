if Mix.env() in [:dev, :test] do
  defmodule Sower.Repo.Seeds.Demo do
    alias Sower.Accounts.DevUser
    alias Sower.Forge.{Connection, Repository}
    alias Sower.Nix.Cache

    alias Sower.Orchestration.{
      Deployment,
      DeploymentEvent,
      Garden,
      GardenSeedGeneration,
      NixProfile,
      Seed,
      SeedDeployment,
      SeedTag,
      Subscription,
      SubscriptionDeployment
    }

    alias Sower.Repo

    def run do
      Repo.transact(fn ->
        {:ok, user} = DevUser.find_or_create()
        Repo.put_org_id(user.org_id)
        now = DateTime.utc_now()

        # Seed.create/2 enqueues realtime deployments, so insert the snapshot directly.
        seed_garden(user, now, %{
          host: "harbor-edge",
          name: "edge-gateway",
          type: "nixos",
          hash: "6shx9zp8gqqj3yy2x95m9c7giqa03kgd",
          channel: "stable",
          zone: "America/Los_Angeles",
          age: 25_200,
          result: :success,
          log:
            "Fetched the signed closure from Harbor Cache.\nActivated the system and verified all units."
        })

        seed_garden(user, now, %{
          host: "willow-build",
          name: "build-runner",
          type: "nixos",
          hash: "r2hv6nqq5qjwylcnl621448hg7bh7n0k",
          channel: "canary",
          zone: "Europe/Amsterdam",
          age: 3_600,
          result: :failure,
          log:
            "Activated the new system.\nThe runner health check timed out; restored the previous generation."
        })

        seed_garden(user, now, %{
          host: "cedar-workstation",
          name: "developer-tools",
          type: "home-manager",
          hash: "8jb0wqvpqb0fgrz9yald9njdh0abs80z",
          channel: "stable",
          zone: "America/New_York",
          age: 300,
          result: nil,
          log: "Downloading the development toolchain from Harbor Cache."
        })

        seed_infrastructure(user.org_id)
        {:ok, user}
      end)
    end

    defp seed_garden(user, now, sample) do
      org_id = user.org_id
      started = DateTime.add(now, -sample.age, :second)
      registered = DateTime.add(started, -2, :day)

      policy = [
        %Subscription.PolicyRule{
          name: "Maintenance",
          actions: ["activate"],
          triggers: ["manual", "scheduled"]
        }
      ]

      garden =
        put_once(
          %Garden{
            sid: "grdn_demo_#{sample.host}",
            org_id: org_id,
            name: sample.host,
            timezone: sample.zone,
            version: "0.13.7",
            policy: policy,
            inserted_at: NaiveDateTime.truncate(DateTime.to_naive(registered), :second)
          },
          [:sid]
        )

      sub =
        put_once(
          %Subscription{
            sid: "sub_demo_#{sample.host}",
            org_id: org_id,
            garden_id: garden.id,
            name: "#{sample.name} / #{sample.channel}",
            seed_name: sample.name,
            seed_type: sample.type,
            timezone: sample.zone,
            schedule: "30 2 * * 2",
            policy: policy,
            rules: [%Subscription.Rule{key: "channel", op: "eq", value: sample.channel}],
            inserted_at: DateTime.truncate(registered, :second),
            updated_at: DateTime.truncate(registered, :second)
          },
          [:sid]
        )

      seed =
        put_once(
          %Seed{
            sid: "seed_demo_#{sample.name}",
            org_id: org_id,
            name: sample.name,
            seed_type: sample.type,
            artifact: "/nix/store/#{sample.hash}-#{sample.type}-#{sample.name}-26.11",
            inserted_at: DateTime.add(started, -2, :hour),
            updated_at: DateTime.add(started, -2, :hour)
          },
          [:sid]
        )

      for {key, value} <- [
            channel: sample.channel,
            origin: "harbor-infrastructure",
            arch: "x86_64-linux"
          ] do
        put_once(%SeedTag{seed_id: seed.id, key: to_string(key), value: value}, [:seed_id, :key],
          skip_org_id: true
        )
      end

      deployment =
        put_once(
          %Deployment{
            sid: "dply_demo_#{sample.host}",
            org_id: org_id,
            garden_id: garden.id,
            state: if(sample.result, do: :completed, else: :acknowledged),
            result: sample.result,
            last_dispatched_at: started,
            deployed_at: sample.result && DateTime.truncate(DateTime.add(started, 120), :second),
            inserted_at: started
          },
          [:sid]
        )

      put_once(
        %SeedDeployment{
          deployment_id: deployment.id,
          seed_id: seed.id,
          subscription_sid: sub.sid,
          subscription_trigger: "manual",
          subscription_action: "activate",
          state: if(sample.result, do: :completed, else: :downloading),
          result: sample.result,
          log: sample.log,
          inserted_at: started
        },
        [:deployment_id, :seed_id],
        skip_org_id: true
      )

      put_once(
        %SubscriptionDeployment{subscription_id: sub.id, deployment_id: deployment.id},
        [:subscription_id, :deployment_id],
        skip_org_id: true
      )

      put_once(
        %DeploymentEvent{
          deployment_id: deployment.id,
          org_id: org_id,
          event: :created,
          reason: :user_triggered,
          actor_sid: user.sid,
          note: "Deploy #{sample.channel} build to #{garden.name}",
          inserted_at: started
        },
        [:deployment_id, :event]
      )

      if sample.result == :success do
        profile = NixProfile.find_or_create!("/nix/var/nix/profiles/system")

        put_once(
          %GardenSeedGeneration{
            org_id: org_id,
            garden_id: garden.id,
            seed_id: seed.id,
            profile_id: profile.id,
            generation_number: 42,
            is_current: true,
            created_at_generation: deployment.deployed_at
          },
          [:garden_id, :seed_id]
        )
      end
    end

    defp seed_infrastructure(org_id) do
      forge =
        put_once(
          %Connection{
            sid: "forge_demo_harbor",
            org_id: org_id,
            name: "Harbor Engineering",
            type: :forgejo,
            url: "https://forge.harbor.invalid",
            client_id: "demo-only",
            client_secret: "demo-only"
          },
          [:sid]
        )

      for name <- ["infrastructure", "workstation-flakes"] do
        put_once(
          %Repository{
            sid: "repo_demo_#{name}",
            org_id: org_id,
            forge_id: forge.id,
            owner: "platform",
            repo: name,
            url: "#{forge.url}/platform/#{name}",
            webhook_secret: "demo-only"
          },
          [:sid]
        )
      end

      for name <- ["harbor-cache", "canary-cache"] do
        put_once(
          %Cache{
            sid: "cache_demo_#{name}",
            org_id: org_id,
            url: "https://#{name}.harbor.invalid",
            public_key: "#{name}.harbor.invalid-1:pTA54BXIlgVOjZH0CCvWkUQSqrlEq7j7xopP5wPFlxM="
          },
          [:sid]
        )
      end
    end

    defp put_once(record, keys, opts \\ []) do
      filters = record |> Map.take(keys) |> Map.to_list()
      Repo.get_by(record.__struct__, filters, opts) || Repo.insert!(record)
    end
  end
end
