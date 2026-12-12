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
end
