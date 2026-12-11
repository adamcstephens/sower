defmodule GardenTest do
  use ExUnit.Case

  import ExUnit.CaptureLog

  setup do
    keys = ["SOWER_ENDPOINT", "SOWER_ACCESS_TOKEN", "SOWER_ACCESS_TOKEN_FILE", "NO_PROXY"]
    env = Map.new(keys, &{&1, System.get_env(&1)})
    config = Garden.Config.get()
    socket = Application.get_env(:garden, Garden.Socket)
    api = Application.get_all_env(SowerClient.ApiClient)

    Enum.each(keys, &System.delete_env/1)
    System.put_env("NO_PROXY", "127.0.0.1")

    on_exit(fn ->
      Enum.each(env, fn
        {key, nil} -> System.delete_env(key)
        {key, value} -> System.put_env(key, value)
      end)

      Application.put_env(:garden, :config, config)
      Application.put_env(:garden, Garden.Socket, socket)
      Application.put_all_env([{SowerClient.ApiClient, api}])
    end)
  end

  test "rejects missing, empty and blank endpoints even with credentials" do
    for overrides <- [%{}, %{endpoint: ""}, %{endpoint: " \t"}] do
      logs =
        capture_log(fn ->
          assert catch_exit(
                   Garden.Config.load(Map.put(overrides, :access_token, "test-token"),
                     skip_config_file: true
                   )
                 ) == 1
        end)

      assert logs =~ "endpoint is required"
    end
  end

  test "rejects an endpoint without credentials" do
    logs =
      capture_log(fn ->
        assert catch_exit(
                 Garden.Config.load(%{endpoint: "http://127.0.0.1:1"}, skip_config_file: true)
               ) == 1
      end)

    assert logs =~ "access_token is required"
  end

  test "loads a configured endpoint without requiring a server connection" do
    endpoint = "http://127.0.0.1:1"

    config =
      Garden.Config.load(%{endpoint: endpoint, access_token: "test-token"},
        skip_config_file: true
      )

    assert config.endpoint == endpoint
    assert config.access_token == "test-token"

    assert Application.fetch_env!(:garden, Garden.Socket)[:uri] ==
             URI.parse("ws://127.0.0.1:1/garden/websocket")
  end

  @tag :tmp_dir
  test "without a server connection, local retention survives restarts and drops removed policies",
       %{
         tmp_dir: root
       } do
    storage = Garden.Storage.read()
    on_exit(fn -> Garden.Storage.write(storage) end)

    config = %{
      "endpoint" => "http://127.0.0.1:1",
      "access_token" => "test-token",
      "profiles_directory" => root,
      "subscriptions" => %{
        "tool" => %{
          "seed_name" => "offline-tool",
          "seed_type" => "package",
          "rules" => ["system=x86_64-linux"],
          "retention" => %{"keep_generations" => 3, "schedule" => "0 0 29 2 *"}
        }
      }
    }

    Garden.Config.load(config, skip_config_file: true)

    assert capture_log(fn -> start_supervised!({Garden.Socket, []}) end) =~
             "Initial connection failed"

    start_supervised!(Garden.Scheduler)
    assert Garden.Scheduler.find_job(:profile_retention)
    Garden.Scheduler.refresh_subscriptions([])
    assert Garden.Scheduler.find_job(:profile_retention)
    stop_supervised!(Garden.Scheduler)
    start_supervised!(Garden.Scheduler)
    assert Garden.Scheduler.find_job(:profile_retention)

    Garden.Config.load(%{config | "subscriptions" => %{}}, skip_config_file: true)
    stop_supervised!(Garden.Scheduler)
    start_supervised!(Garden.Scheduler)
    refute Garden.Scheduler.find_job(:profile_retention)
  end
end
