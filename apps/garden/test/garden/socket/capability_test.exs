defmodule Garden.Socket.CapabilityTest do
  use ExUnit.Case, async: false

  import Slipstream.Signatures, only: [command: 1]

  test "advertises the supported profile types when joining its private channel" do
    storage = Garden.Storage.read()
    on_exit(fn -> Garden.Storage.write(storage) end)

    Garden.Storage.write(%Garden.Storage{garden_sid: "override-capable-garden"})
    socket = %{Slipstream.new_socket() | channel_pid: self()}

    assert {:ok, _socket} =
             Garden.Socket.handle_join("garden:lobby", %{"conn_sid" => "connection"}, socket)

    assert_received command(%Slipstream.Commands.JoinTopic{
                      topic: "garden:override-capable-garden",
                      payload: payload
                    })

    assert payload == %{
             direct_override: true,
             subscription_profile_types: ["package", "devshell"]
           }
  end

  test "ignores the removed service capability and does not sync unsupported devshells" do
    reply = %{"conn_sid" => "connection", "subscription_profile_types" => ["package", "service"]}

    assert {:ok, socket} =
             Garden.Socket.handle_join("garden:peer", reply, Slipstream.new_socket())

    assert socket.assigns.subscription_profile_types == ["package"]

    subscriptions =
      Enum.map(
        ["package", "devshell"],
        &%SowerClient.Orchestration.Subscription{seed_type: &1}
      )

    synced =
      Garden.Socket.Lifecycle.subscriptions_for_server(
        subscriptions,
        socket.assigns.subscription_profile_types
      )

    assert Enum.map(synced, & &1.seed_type) == ["package"]
  end
end
