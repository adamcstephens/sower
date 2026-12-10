defmodule SowerClient.ConfigTest do
  use ExUnit.Case, async: true

  alias SowerClient.Config

  describe "xdg_config_path/2" do
    test "respects XDG_CONFIG_HOME when set and file exists" do
      tmp_dir = System.tmp_dir!()
      config_home = Path.join(tmp_dir, "xdg_config_#{:rand.uniform(1000)}")
      config_file = Path.join([config_home, "sower", "client.json"])

      # Create the config file so the fallback to /etc doesn't trigger
      File.mkdir_p!(Path.dirname(config_file))
      File.write!(config_file, "{}")

      with_env(%{"XDG_CONFIG_HOME" => config_home}, fn ->
        result = Config.xdg_config_path("sower", "client.json")
        assert result == config_file
      end)

      File.rm_rf!(config_home)
    end

    test "falls back to system config when user config file does not exist" do
      tmp_dir = System.tmp_dir!()
      config_home = Path.join(tmp_dir, "empty_config_#{:rand.uniform(1000)}")
      File.mkdir_p!(config_home)

      with_env(
        %{
          "XDG_CONFIG_HOME" => config_home,
          "USER" => "testuser"
        },
        fn ->
          result = Config.xdg_config_path("sower", "client.json")
          assert result == "/etc/sower/client.json"
        end
      )

      File.rm_rf!(config_home)
    end

    test "returns system config path for root user regardless of file existence" do
      tmp_dir = System.tmp_dir!()
      config_home = Path.join(tmp_dir, "root_config_#{:rand.uniform(1000)}")
      config_file = Path.join([config_home, "sower", "client.json"])

      # Create a config file (root ignores it anyway)
      File.mkdir_p!(Path.dirname(config_file))
      File.write!(config_file, "{}")

      with_env(
        %{
          "XDG_CONFIG_HOME" => config_home,
          "USER" => "root"
        },
        fn ->
          result = Config.xdg_config_path("sower", "client.json")
          assert result == "/etc/sower/client.json"
        end
      )

      File.rm_rf!(config_home)
    end
  end

  describe "xdg_state_path/1" do
    test "respects XDG_STATE_HOME when set" do
      with_env(%{"XDG_STATE_HOME" => "/custom/state"}, fn ->
        result = Config.xdg_state_path("sower-garden")
        assert result =~ "/custom/state/sower-garden"
      end)
    end
  end

  describe "default_client_name/0" do
    test "returns USER@HOST for non-sower-garden users" do
      {:ok, hostname} = :inet.gethostname()
      hostname = to_string(hostname)

      with_env(%{"USER" => "alice"}, fn ->
        assert Config.default_client_name() == "alice@#{hostname}"
      end)
    end

    test "returns HOST for sower-garden user" do
      {:ok, hostname} = :inet.gethostname()
      hostname = to_string(hostname)

      with_env(%{"USER" => "sower-garden"}, fn ->
        assert Config.default_client_name() == hostname
      end)
    end
  end

  describe "parse_file_values/1" do
    setup do
      tmp_dir = System.tmp_dir!()
      token_file = Path.join(tmp_dir, "test_token_#{:rand.uniform(1000)}")
      File.write!(token_file, "secret-token-123\n")

      on_exit(fn -> File.rm(token_file) end)

      %{token_file: token_file}
    end

    test "expands _file suffix and reads file content", %{token_file: token_file} do
      config = %{"access_token_file" => token_file, "endpoint" => "https://example.com"}

      result = Config.parse_file_values(config)

      assert result["access_token"] == "secret-token-123"
      assert result["endpoint"] == "https://example.com"
      refute Map.has_key?(result, "access_token_file")
    end

    test "handles atom keys", %{token_file: token_file} do
      config = %{access_token_file: token_file, endpoint: "https://example.com"}

      result = Config.parse_file_values(config)

      assert result["access_token"] == "secret-token-123"
      assert result["endpoint"] == "https://example.com"
    end

    test "leaves non-file keys unchanged" do
      config = %{"endpoint" => "https://example.com", "name" => "myhost"}

      result = Config.parse_file_values(config)

      assert result == config
    end

    test "prefers direct values over _file values without reading files" do
      config = %{
        "access_token" => "token-from-env",
        "access_token_file" => "/nonexistent/access_token"
      }

      result = Config.parse_file_values(config)

      assert result["access_token"] == "token-from-env"
      refute Map.has_key?(result, "access_token_file")
    end

    test "expands environment variables in _file paths", %{token_file: token_file} do
      token_dir = Path.dirname(token_file)
      token_name = Path.basename(token_file)

      result =
        with_env(%{"TOKEN_DIR" => token_dir}, fn ->
          Config.parse_file_values(%{"access_token_file" => "$TOKEN_DIR/#{token_name}"})
        end)

      assert result["access_token"] == "secret-token-123"
    end

    test "expands tilde in _file paths", %{token_file: token_file} do
      user_home = System.user_home()
      token_name = "config_token_#{:rand.uniform(1000)}"
      home_token_file = Path.join(user_home, token_name)

      File.cp!(token_file, home_token_file)

      on_exit(fn -> File.rm(home_token_file) end)

      result = Config.parse_file_values(%{"access_token_file" => "~/#{token_name}"})

      assert result["access_token"] == "secret-token-123"
    end

    test "raises a clear error when an env variable is missing in _file path" do
      assert_raise ArgumentError,
                   "Invalid path for access_token_file: missing environment variable MISSING_TOKEN_DIR",
                   fn ->
                     Config.parse_file_values(%{
                       "access_token_file" => "$MISSING_TOKEN_DIR/token"
                     })
                   end
    end
  end

  describe "read_config_file/1" do
    setup do
      tmp_dir = System.tmp_dir!()
      config_file = Path.join(tmp_dir, "test_config_#{:rand.uniform(1000)}.json")

      config_data = %{
        "endpoint" => "https://my.sower.dev",
        "cache" => "attic://server:cache"
      }

      File.write!(config_file, Jason.encode!(config_data))

      on_exit(fn -> File.rm(config_file) end)

      %{config_file: config_file, config_data: config_data}
    end

    test "reads and parses JSON config file", %{
      config_file: config_file,
      config_data: config_data
    } do
      result = Config.read_config_file(config_file)
      assert result == config_data
    end

    test "returns empty map when file doesn't exist" do
      result = Config.read_config_file("/nonexistent/path.json")
      assert result == %{}
    end
  end

  describe "load/2" do
    setup do
      tmp_dir = System.tmp_dir!()
      config_file = Path.join(tmp_dir, "test_config_#{:rand.uniform(1000)}.json")

      config_data = %{
        "endpoint" => "https://my.sower.dev",
        "caches" => ["attic://server:cache"],
        "name" => "testhost"
      }

      File.write!(config_file, Jason.encode!(config_data))

      on_exit(fn -> File.rm(config_file) end)

      %{config_file: config_file}
    end

    test "loads config with defaults and overrides", %{config_file: config_file} do
      expanded_config =
        with_env(%{"TEST_STATE_DIR" => "/var/lib/test"}, fn ->
          Config.load(
            overrides: %{"name" => "override-host"},
            config_path: config_file,
            defaults: %{"state_directory" => "$TEST_STATE_DIR"}
          )
        end)

      assert %Config{} = expanded_config
      assert expanded_config.endpoint == "https://my.sower.dev"
      assert expanded_config.caches == ["attic://server:cache"]
      assert expanded_config.name == "override-host"
      assert expanded_config.state_directory == "/var/lib/test"
    end

    test "returns struct when no config file exists" do
      config =
        Config.load(
          config_path: "/nonexistent/path.json",
          defaults: %{"endpoint" => "https://default.com"}
        )

      assert %Config{} = config
      assert config.endpoint == "https://default.com"
    end

    test "raises a clear error when state_directory references a missing env var", %{
      config_file: config_file
    } do
      assert_raise ArgumentError,
                   "Invalid path for state_directory: missing environment variable MISSING_STATE_DIR",
                   fn ->
                     Config.load(
                       config_path: config_file,
                       defaults: %{"state_directory" => "$MISSING_STATE_DIR/sower"}
                     )
                   end
    end

    test "prefers access_token override over access_token_file from config", %{
      config_file: config_file
    } do
      config_data = %{
        "access_token_file" => "/nonexistent/access_token"
      }

      File.write!(config_file, Jason.encode!(config_data))

      config =
        Config.load(config_path: config_file, overrides: %{"access_token" => "token-from-env"})

      assert %Config{} = config
      assert config.access_token == "token-from-env"
    end

    test "casts map-format policy from config" do
      tmp_dir = System.tmp_dir!()
      config_file = Path.join(tmp_dir, "policy_map_config_#{:rand.uniform(1000)}.json")

      config_data = %{
        "endpoint" => "https://my.sower.dev",
        "subscriptions" => %{
          "myhost" => %{
            "seed_name" => "myhost",
            "seed_type" => "nixos",
            "policy" => %{
              "weekday_activate" => %{
                "actions" => ["activate"],
                "triggers" => ["manual", "scheduled"]
              },
              "weekend_reboot" => %{
                "actions" => ["restart"],
                "triggers" => ["manual"]
              }
            }
          }
        }
      }

      File.write!(config_file, Jason.encode!(config_data))
      on_exit(fn -> File.rm(config_file) end)

      config = Config.load(config_path: config_file)

      assert %Config{} = config
      [sub] = config.subscriptions
      assert sub.name == "myhost"
      assert is_map(sub.policy)
      assert map_size(sub.policy) == 2
      assert Map.has_key?(sub.policy, "weekday_activate")
      assert Map.has_key?(sub.policy, "weekend_reboot")
      assert sub.policy["weekday_activate"].actions == ["activate"]
    end

    test "casts garden-level policy and timezone" do
      tmp_dir = System.tmp_dir!()
      config_file = Path.join(tmp_dir, "garden_policy_config_#{:rand.uniform(1000)}.json")

      config_data = %{
        "endpoint" => "https://my.sower.dev",
        "timezone" => "America/Denver",
        "policy" => %{
          "direct_push" => %{
            "actions" => ["activate"],
            "triggers" => ["direct"]
          }
        }
      }

      File.write!(config_file, Jason.encode!(config_data))
      on_exit(fn -> File.rm(config_file) end)

      config = Config.load(config_path: config_file)

      assert config.timezone == "America/Denver"
      assert config.policy["direct_push"].actions == ["activate"]
      assert config.policy["direct_push"].triggers == ["direct"]
    end

    test "keeps restart units local and accepts one profile per seed type and name" do
      config =
        load_subscriptions(%{
          "worker" =>
            Map.put(profile_subscription("service"), "restart_units", ["worker@blue.service"]),
          "tools" => profile_subscription("package"),
          "shell" => profile_subscription("devshell")
        })

      assert config.restart_units == %{"worker" => ["worker@blue.service"]}
      refute Jason.encode!(config.subscriptions) =~ "restart_units"
      refute Jason.encode!(config.subscriptions) =~ "worker@blue.service"
    end

    test "keeps generation retention out of subscription sync for all activation types" do
      types = ["nixos", "home-manager", "package", "devshell", "service"]

      subscriptions =
        Map.new(types, fn type ->
          {type, Map.put(profile_subscription(type), "retention", %{"keep_generations" => 3})}
        end)

      config = load_subscriptions(subscriptions)

      assert config.retention == Map.new(types, &{&1, 3})

      baseline =
        load_subscriptions(
          Map.new(subscriptions, fn {name, sub} ->
            {name, Map.delete(sub, "retention")}
          end)
        )

      payload = %{subscriptions: Enum.map(config.subscriptions, &Map.from_struct/1)}
      assert payload.subscriptions == Enum.map(baseline.subscriptions, &Map.from_struct/1)
      refute Jason.encode!(payload) =~ "keep_generations"
    end

    test "rejects invalid retention and ignores a top-level retention setting" do
      assert Config.load(skip_config_file: true, overrides: %{"retention" => %{"tool" => 3}}).retention ==
               %{}

      for retention <- [
            nil,
            3,
            %{},
            %{"keep_generations" => 0},
            %{"keep_generations" => -1},
            %{"keep_generations" => "3"},
            %{"keep_generations" => 3.0},
            %{"keep_generations" => 3, "unused" => true}
          ] do
        assert_raise ArgumentError, ~r/retention.keep_generations/, fn ->
          load_subscriptions(%{
            "tool" => Map.put(profile_subscription("package"), "retention", retention)
          })
        end
      end
    end

    test "rejects differing explicit counts for the system profile" do
      system = profile_subscription("nixos")
      one = Map.put(system, "retention", %{"keep_generations" => 1})
      two = Map.put(system, "retention", %{"keep_generations" => 2})

      assert_raise ArgumentError, ~r/conflicting retention.*nixos/, fn ->
        load_subscriptions(%{"first" => one, "second" => two})
      end

      assert load_subscriptions(%{"first" => one, "second" => one}).retention ==
               %{"first" => 1, "second" => 1}

      assert load_subscriptions(%{"first" => one, "second" => system}).retention == %{
               "first" => 1
             }
    end

    test "compares home-manager retention by username selector, not seed name" do
      alice = %{
        "seed_type" => "home-manager",
        "seed_name" => "first",
        "rules" => ["username=alice"],
        "retention" => %{"keep_generations" => 1}
      }

      second = %{alice | "seed_name" => "second", "retention" => %{"keep_generations" => 2}}
      bob = %{second | "rules" => ["username=bob"]}

      for sub <- [second, %{second | "rules" => []}] do
        assert_raise ArgumentError, ~r/conflicting retention.*home-manager/, fn ->
          load_subscriptions(%{"first" => alice, "second" => sub})
        end
      end

      assert load_subscriptions(%{"first" => alice, "second" => bob}).retention ==
               %{"first" => 1, "second" => 2}

      assert load_subscriptions(%{
               "first" => alice,
               "second" => Map.drop(second, ["rules", "retention"])
             }).retention ==
               %{"first" => 1}
    end

    test "does not apply retention to a second subscription that reuses the same name" do
      one =
        Map.merge(profile_subscription("nixos"), %{
          "name" => "shared",
          "retention" => %{"keep_generations" => 1}
        })

      two = Map.put(profile_subscription("package"), "name", "shared")

      assert_raise ArgumentError, ~r/duplicate subscription name.*shared/, fn ->
        load_subscriptions([one, two])
      end
    end

    test "rejects ambiguous or unsafe profile subscriptions" do
      sub = profile_subscription("package")

      for {subscriptions, message} <- [
            {%{"a" => sub, "b" => sub}, ~r/duplicate.*package/},
            {%{"../escape" => sub}, ~r/invalid profile subscription name/},
            {%{"a" => Map.put(sub, "rules", [])}, ~r/system/},
            {%{"a" => Map.put(sub, "restart_units", [])}, ~r/only service/},
            {%{"a" => Map.put(profile_subscription("service"), "restart_units", ["*.service"])},
             ~r/literal systemd/}
          ] do
        assert_raise ArgumentError, message, fn -> load_subscriptions(subscriptions) end
      end
    end

    test "selects separate system and user profile roots" do
      with_env(%{"USER" => "sower-garden"}, fn ->
        config = Config.load(skip_config_file: true)
        assert config.profiles_directory == "/nix/var/nix/profiles/sower"
        assert config.systemd_scope == "system"
      end)

      with_env(%{"USER" => "alice", "XDG_STATE_HOME" => "/alice/state"}, fn ->
        config = Config.load(skip_config_file: true)
        assert config.profiles_directory == "/alice/state/nix/profiles/sower"
        assert config.systemd_scope == "user"
      end)
    end

    test "defaults garden policy to empty, which denies direct deploys" do
      config = Config.load(skip_config_file: true)

      assert config.policy == %{}
      assert is_nil(config.timezone)
    end
  end

  test "rejects nonpositive VM admission budgets" do
    spec = Config.build_spec()

    for dimension <- ["vms", "cpus", "memory", "scratch_bytes"], value <- [0, -1] do
      assert {:error, _errors} =
               OpenApiSpex.cast_value(
                 %{"vm_capacity" => %{dimension => value}},
                 spec.components.schemas["Config"],
                 spec
               )
    end
  end

  defp load_subscriptions(subscriptions) do
    Config.load(skip_config_file: true, overrides: %{"subscriptions" => subscriptions})
  end

  defp profile_subscription(type) do
    %{"seed_type" => type, "seed_name" => "tool", "rules" => ["system=x86_64-linux"]}
  end

  # Helper to temporarily set environment variables
  defp with_env(env_vars, fun) do
    original_env =
      Enum.map(env_vars, fn {key, _value} ->
        {key, System.get_env(key)}
      end)
      |> Map.new()

    try do
      Enum.each(env_vars, fn {key, value} ->
        System.put_env(key, value)
      end)

      fun.()
    after
      Enum.each(original_env, fn {key, value} ->
        if value do
          System.put_env(key, value)
        else
          System.delete_env(key)
        end
      end)
    end
  end
end
