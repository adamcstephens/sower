defmodule Garden.AdminSocketTest do
  use ExUnit.Case, async: true

  alias Garden.AdminSocket
  alias Garden.AdminSocket.{Creds, Policy}
  alias SowerClient.Admin

  describe "authorized?/2" do
    test "authorizes a matching uid" do
      creds = %Creds{pid: 1, uid: 1000, gid: 50}
      policy = %Policy{allowed_uids: [0, 1000], allowed_gids: [999]}
      assert AdminSocket.authorized?(creds, policy)
    end

    test "authorizes a matching gid" do
      creds = %Creds{pid: 1, uid: 1234, gid: 999}
      policy = %Policy{allowed_uids: [0], allowed_gids: [999]}
      assert AdminSocket.authorized?(creds, policy)
    end

    test "rejects when neither uid nor gid match" do
      creds = %Creds{pid: 1, uid: 1234, gid: 50}
      policy = %Policy{allowed_uids: [0], allowed_gids: [999]}
      refute AdminSocket.authorized?(creds, policy)
    end
  end

  describe "request dispatch" do
    test "streams structured seed progress and completes after activation" do
      parent = self()
      sub = %SowerClient.Orchestration.Subscription{seed_name: "host", seed_type: "nixos"}

      deployment = %SowerClient.Orchestration.Deployment{
        sid: "dep-1",
        request_id: "request-1",
        seed_deployments: [
          %SowerClient.Orchestration.SeedDeployment{
            seed: %SowerClient.Seed{sid: "seed-1", name: "host", seed_type: "nixos"}
          }
        ]
      }

      path =
        start_socket(fn %Admin.Deploy{wait: true} = command -> {:wait, sub, command} end,
          observe: fn ^sub, %Admin.Deploy{logs: true}, 3_600_000 ->
            send(self(), {:deployment_wait, "request-1", :accepted})
            send(self(), {:deployment_wait, "request-1", {:deployment, deployment}})
            send(parent, {:observer, self()})
            {:ok, "request-1", parent}
          end
        )

      result =
        Task.async(fn ->
          request(path, %{
            "id" => "wait-1",
            "kind" => "deploy",
            "payload" => %{"seed_type" => "nixos", "logs" => true}
          })
        end)

      assert_receive {:observer, observer}, 1_000
      assert Task.yield(result, 20) == nil
      send(observer, {:deployment_wait, "request-1", {:started, "seed-1"}})
      slots = :atomics.new(1, signed: false)
      forward = Garden.DeploymentWait.log_sender(observer, "request-1", slots)

      forward.(%SowerClient.Orchestration.SeedDeploymentLog{
        seed_sid: "seed-1",
        sequence: 1,
        output: String.duplicate(<<0>>, 16_000) <> "installing\r\e\n"
      })

      assert Task.yield(result, 20) == nil
      send(observer, {:deployment_wait, "request-1", {:succeeded, "seed-1"}})
      frames = Task.await(result)

      assert [
               %{"event" => "checking", "request_id" => "request-1"},
               %{
                 "event" => "queued",
                 "deployment_id" => "dep-1",
                 "seeds" => [
                   %{"sid" => "seed-1", "name" => "host", "seed_type" => "nixos"}
                 ]
               },
               %{"event" => "started", "sid" => "seed-1"},
               %{
                 "event" => "log",
                 "sid" => "seed-1",
                 "sequence" => 1,
                 "output" => "installing\n"
               },
               %{"event" => "succeeded", "sid" => "seed-1"}
             ] == for(%{"kind" => "ok", "progress" => event} <- frames, do: event)

      assert List.last(frames) == %{
               "v" => 1,
               "id" => "wait-1",
               "kind" => "complete",
               "exit_code" => 0
             }
    end

    test "closing a waiting client terminates only its observer" do
      parent = self()
      sub = %SowerClient.Orchestration.Subscription{seed_name: "host", seed_type: "nixos"}

      path =
        start_socket(fn %Admin.Deploy{wait: true} = command -> {:wait, sub, command} end,
          observe: fn _, _, _ ->
            send(parent, {:observer, self()})
            {:ok, "request-1", parent}
          end
        )

      client = connect(path)
      :ok = :gen_tcp.send(client, [Jason.encode!(%{"kind" => "deploy"}), "\n"])
      assert_receive {:observer, observer}, 1_000
      monitor = Process.monitor(observer)
      :gen_tcp.close(client)
      assert_receive {:DOWN, ^monitor, :process, ^observer, :normal}, 1_000
    end

    test "passes the typed command to the handler and streams ok then complete" do
      test_pid = self()

      path =
        start_socket(fn message ->
          send(test_pid, {:handled, message})
          {:ok, "deployment enqueued"}
        end)

      frames =
        request(path, %{
          "v" => 1,
          "id" => "req-1",
          "kind" => "deploy",
          "payload" => %{"seed_type" => "nixos", "force" => true}
        })

      assert_received {:handled, %Admin.Deploy{seed_type: "nixos", force: true}}

      assert [ok, complete] = frames
      assert ok == %{"v" => 1, "id" => "req-1", "kind" => "ok", "data" => "deployment enqueued"}
      assert complete == %{"v" => 1, "id" => "req-1", "kind" => "complete", "exit_code" => 0}
    end

    test "streams an error then non-zero complete for an error result" do
      path = start_socket(fn _ -> {:error, "subscription not found"} end)

      assert [error, complete] = request(path, %{"id" => "req-2", "kind" => "deploy"})

      assert error == %{
               "v" => 1,
               "id" => "req-2",
               "kind" => "error",
               "data" => "subscription not found"
             }

      assert complete == %{"v" => 1, "id" => "req-2", "kind" => "complete", "exit_code" => 1}
    end

    test "encodes a status report on the ok frame" do
      report =
        Admin.StatusReport.cast!(%{
          version: "9.9.9",
          active_deployments: ["dep-1"],
          pending_deployments: [
            %{seed_sid: "seed_pending", seed_url: "https://sower.example/seeds/seed_pending"}
          ],
          credentials_rejected_at: "2026-08-29T00:00:00Z"
        })

      path = start_socket(fn _ -> {:status, report} end)

      assert [ok, complete] = request(path, %{"id" => "req-3", "kind" => "status"})

      assert ok == %{
               "v" => 1,
               "id" => "req-3",
               "kind" => "ok",
               "status" => %{
                 "version" => "9.9.9",
                 "active_deployments" => ["dep-1"],
                 "running_deployments" => nil,
                 "pending_deployments" => [
                   %{
                     "seed_sid" => "seed_pending",
                     "seed_url" => "https://sower.example/seeds/seed_pending",
                     "name" => nil,
                     "seed_type" => nil,
                     "updated_at" => nil
                   }
                 ],
                 "credentials_rejected_at" => "2026-08-29T00:00:00Z"
               }
             }

      assert complete["kind"] == "complete"
      assert complete["exit_code"] == 0
    end

    test "dispatches a reregister request" do
      path = start_socket(fn %Admin.Reregister{} -> {:ok, "re-registered as grdn_new"} end)

      assert [ok, complete] = request(path, %{"id" => "req-5", "kind" => "reregister"})

      assert ok == %{
               "v" => 1,
               "id" => "req-5",
               "kind" => "ok",
               "data" => "re-registered as grdn_new"
             }

      assert complete["exit_code"] == 0
    end

    test "drops the connection on an over-long request line" do
      path = start_socket(fn _ -> {:ok, "unreachable"} end)

      oversized = %{
        "id" => "req-4",
        "kind" => "deploy",
        "payload" => %{"sid" => String.duplicate("x", 70_000)}
      }

      # The connection is dropped without any reply frame.
      assert request(path, oversized) == []
    end

    test "rejects an unknown kind" do
      path = start_socket(fn _ -> {:ok, "unreachable"} end)

      assert [error, complete] = request(path, %{"id" => "req-5", "kind" => "frobnicate"})
      assert error["kind"] == "error"
      assert error["data"] =~ "invalid request"
      assert complete["exit_code"] == 1
    end

    test "rejects malformed JSON" do
      path = start_socket(fn _ -> {:ok, "unreachable"} end)

      socket = connect(path)
      :gen_tcp.send(socket, ["not json\n"])
      frames = recv_frames(socket)
      :gen_tcp.close(socket)

      assert [error, complete] = frames
      assert error["kind"] == "error"
      assert error["data"] =~ "invalid request"
      assert complete["exit_code"] == 1
    end

    test "default handler reports the garden version on status" do
      path = start_socket(&Garden.Admin.handle/1)

      assert [ok, _complete] = request(path, %{"id" => "req-6", "kind" => "status"})
      assert ok["kind"] == "ok"
      assert ok["status"]["version"] == to_string(Application.spec(:garden, :vsn))
      assert ok["status"]["active_deployments"] == []
    end
  end

  defp start_socket(handler, opts \\ []) do
    tmp = Path.join(System.tmp_dir!(), "admin-socket-#{System.unique_integer([:positive])}")
    path = Path.join(tmp, "admin.sock")

    {:ok, pid} = AdminSocket.start_link([name: nil, socket_path: path, handler: handler] ++ opts)

    on_exit(fn ->
      # The socket is linked to the (now-exited) test process, so it may already
      # be terminating; cleanup is best-effort.
      try do
        GenServer.stop(pid)
      catch
        :exit, _ -> :ok
      end

      File.rm_rf!(tmp)
    end)

    path
  end

  defp request(path, payload) do
    socket = connect(path)
    :gen_tcp.send(socket, [Jason.encode!(payload), "\n"])
    frames = recv_frames(socket)
    :gen_tcp.close(socket)
    frames
  end

  defp connect(path) do
    {:ok, socket} =
      :gen_tcp.connect({:local, path}, 0, [:binary, {:active, false}, {:packet, :line}])

    socket
  end

  defp recv_frames(socket, acc \\ []) do
    case :gen_tcp.recv(socket, 0, 2_000) do
      {:ok, line} ->
        frame = line |> String.trim_trailing("\n") |> Jason.decode!()
        acc = [frame | acc]

        if frame["kind"] == "complete" do
          Enum.reverse(acc)
        else
          recv_frames(socket, acc)
        end

      {:error, :closed} ->
        Enum.reverse(acc)
    end
  end
end
