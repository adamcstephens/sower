defmodule Garden.RetentionConfigTest do
  use ExUnit.Case, async: false

  alias Garden.{Config, Profile}

  test "retention stays off the wire and uses the installed path for managed profiles" do
    subscriptions =
      Map.new(["package", "devshell", "service"], fn type ->
        {type,
         %{
           "seed_type" => type,
           "seed_name" => "example",
           "rules" => ["system=x86_64-linux"],
           "retention" => %{"keep_generations" => 3}
         }}
      end)

    config = load(subscriptions)

    baseline =
      load(Map.new(subscriptions, fn {name, sub} -> {name, Map.delete(sub, "retention")} end))

    assert Jason.encode!(config.subscriptions) == Jason.encode!(baseline.subscriptions)

    expected =
      for sub <- config.subscriptions do
        assert {:ok, path} = Profile.subscription_path(sub, config.profiles_directory)
        {{:managed, path}, 3, "0 0 * * *"}
      end

    assert Config.retention_jobs(config) == {:ok, Enum.sort(expected)}
  end

  test "unions explicit schedules for NixOS and ignores unset policies even with shared names" do
    base = %{"name" => "shared", "seed_type" => "nixos", "seed_name" => "host"}
    midnight = Map.put(base, "retention", %{"keep_generations" => 3})
    monday = Map.put(base, "retention", %{"keep_generations" => 3, "schedule" => "0  3 * * MON"})

    assert Config.retention_jobs(load([base, monday, midnight, monday])) ==
             {:ok, [{:nixos, 3, "0 0 * * *"}, {:nixos, 3, "0 3 * * MON"}]}

    conflict = Map.put(base, "retention", %{"keep_generations" => 4})
    assert {:error, reason} = Config.retention_jobs(load([midnight, conflict]))
    assert reason =~ "conflicting retention.keep_generations"
  end

  test "validates cron fields with the scheduler parser" do
    for schedule <- [
          "@daily",
          "@daily * * * *",
          "0 * * *",
          "0 0 * * * *",
          "0 25 * * *",
          "*/-1 * * * *",
          "0 0 1xW * *",
          "*/2/3 * * * *"
        ] do
      sub = %{
        "seed_type" => "nixos",
        "retention" => %{"keep_generations" => 3, "schedule" => schedule}
      }

      assert_raise ArgumentError, ~r/valid five-field cron expression/, fn ->
        Config.load(
          %{
            "endpoint" => "http://127.0.0.1:1",
            "access_token" => "fixture-token",
            "subscriptions" => %{"host" => sub}
          },
          skip_config_file: true
        )
      end
    end
  end

  test "normalizes named self and implicit self to the same Home Manager profile" do
    user = Profile.get_username!()
    explicit = home_manager(["username=#{user}"], 2)
    implicit = home_manager([], 2)

    assert Config.retention_jobs(load(%{"explicit" => explicit, "implicit" => implicit}, "user")) ==
             {:ok, [{{:home_manager, nil}, 2, "0 0 * * *"}]}

    assert {:error, reason} =
             Config.retention_jobs(
               load(%{"explicit" => explicit, "implicit" => home_manager([], 3)}, "user")
             )

    assert reason =~ "conflicting retention.keep_generations"

    assert {:error, reason} =
             Config.retention_jobs(
               load(%{"other" => home_manager(["username=#{user}-other"], 2)}, "user")
             )

    assert reason =~ "only target the current user"
  end

  test "requires a unique explicit Home Manager user in a system garden" do
    alice = home_manager(["username=alice"], 2)
    bob = home_manager(["username=bob"], 3)

    assert Config.retention_jobs(load(%{"first" => alice, "second" => bob})) ==
             {:ok,
              [
                {{:home_manager, "alice"}, 2, "0 0 * * *"},
                {{:home_manager, "bob"}, 3, "0 0 * * *"}
              ]}

    empty_user = %{"key" => "username", "op" => "eq", "value" => ""}

    for rules <- [[], [empty_user], ["username=alice", "username=bob"]] do
      assert {:error, reason} =
               Config.retention_jobs(load(%{"invalid" => home_manager(rules, 2)}))

      assert reason =~ "requires one unambiguous username equality rule"
    end
  end

  defp home_manager(rules, count) do
    %{
      "seed_type" => "home-manager",
      "seed_name" => "example",
      "rules" => rules,
      "retention" => %{"keep_generations" => count}
    }
  end

  defp load(subscriptions, scope \\ "system") do
    SowerClient.Config.load(
      skip_config_file: true,
      overrides: %{
        "subscriptions" => subscriptions,
        "systemd_scope" => scope,
        "profiles_directory" => "/var/lib/sower-test/profiles"
      }
    )
  end
end
