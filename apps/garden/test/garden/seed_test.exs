defmodule Garden.SeedTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Garden.Seed
  alias SowerClient.Seed, as: ClientSeed

  describe "activate/1" do
    test "returns noop when activation is disabled" do
      Application.put_env(:garden, :enable_activation, false)
      on_exit(fn -> Application.put_env(:garden, :enable_activation, true) end)

      seed = %ClientSeed{name: "test", seed_type: "nixos", artifact: "/nix/store/xyz"}
      assert {:ok, ["noop"]} = Seed.activate(seed)
    end

    test "uses socket when available" do
      {socket_path, server_pid} =
        start_mock_server(fn request_line, client_socket ->
          request = Jason.decode!(request_line)
          assert request["type"] == "nixos"
          assert request["path"] == "/nix/store/xyz"
          assert request["mode"] == "switch"
          refute Map.has_key?(request, "keep_generations")

          send_response(client_socket, %{id: request["id"], type: "output", data: "activating..."})

          send_response(client_socket, %{id: request["id"], type: "complete", exit_code: 0})
        end)

      Application.put_env(:garden, :activator_socket, socket_path)

      on_exit(fn ->
        Application.delete_env(:garden, :activator_socket)
        stop_mock_server(server_pid)
        File.rm_rf!(Path.dirname(socket_path))
      end)

      seed = %ClientSeed{name: "test", seed_type: "nixos", artifact: "/nix/store/xyz"}
      assert {:ok, ["activating..."]} = Seed.activate(seed)
    end

    test "a successful old activator warns without replaying the activation" do
      parent = self()

      {socket_path, server_pid} =
        start_mock_server(fn request_line, client_socket ->
          request = Jason.decode!(request_line)
          send(parent, {:keep, request["keep_generations"]})
          send_response(client_socket, %{id: request["id"], type: "complete", exit_code: 0})
        end)

      Application.put_env(:garden, :activator_socket, socket_path)

      on_exit(fn ->
        Application.delete_env(:garden, :activator_socket)
        stop_mock_server(server_pid)
        File.rm_rf!(Path.dirname(socket_path))
      end)

      seed = %ClientSeed{name: "test", seed_type: "nixos", artifact: "/nix/store/xyz"}

      log =
        capture_log(fn ->
          assert {:ok, [warning]} =
                   Seed.activate(seed, "boot", fn _ -> :ok end, 0x1_0000_0000_0000_0000)

          assert warning =~ "did not acknowledge generation retention"
        end)

      assert log =~ "did not acknowledge"
      assert_received {:keep, 0xFFFF_FFFF_FFFF_FFFF}
      refute_received {:keep, _}
    end

    test "uses socket for home-manager without mode" do
      {socket_path, server_pid} =
        start_mock_server(fn request_line, client_socket ->
          request = Jason.decode!(request_line)
          assert request["type"] == "home-manager"
          assert request["path"] == "/nix/store/hm"
          refute Map.has_key?(request, "mode")

          send_response(client_socket, %{id: request["id"], type: "complete", exit_code: 0})
        end)

      Application.put_env(:garden, :activator_socket, socket_path)

      on_exit(fn ->
        Application.delete_env(:garden, :activator_socket)
        stop_mock_server(server_pid)
        File.rm_rf!(Path.dirname(socket_path))
      end)

      seed = %ClientSeed{name: "test", seed_type: "home-manager", artifact: "/nix/store/hm"}
      assert {:ok, []} = Seed.activate(seed)
    end

    test "logs error on socket activation failure" do
      {socket_path, server_pid} =
        start_mock_server(fn request_line, client_socket ->
          request = Jason.decode!(request_line)

          send_response(client_socket, %{
            id: request["id"],
            type: "error",
            data: "permission denied"
          })

          send_response(client_socket, %{id: request["id"], type: "complete", exit_code: 1})
        end)

      Application.put_env(:garden, :activator_socket, socket_path)

      on_exit(fn ->
        Application.delete_env(:garden, :activator_socket)
        stop_mock_server(server_pid)
        File.rm_rf!(Path.dirname(socket_path))
      end)

      seed = %ClientSeed{name: "test", seed_type: "nixos", artifact: "/nix/store/xyz"}

      log =
        capture_log(fn ->
          assert {:error, 1, ["permission denied"]} = Seed.activate(seed)
        end)

      assert log =~ "Failed to activate"
    end
  end

  describe "activate/2" do
    test "passes mode argument through to nixos activation" do
      {socket_path, server_pid} =
        start_mock_server(fn request_line, client_socket ->
          request = Jason.decode!(request_line)
          assert request["type"] == "nixos"
          assert request["path"] == "/nix/store/xyz"
          assert request["mode"] == "boot"

          send_response(client_socket, %{id: request["id"], type: "complete", exit_code: 0})
        end)

      Application.put_env(:garden, :activator_socket, socket_path)

      on_exit(fn ->
        Application.delete_env(:garden, :activator_socket)
        stop_mock_server(server_pid)
        File.rm_rf!(Path.dirname(socket_path))
      end)

      seed = %ClientSeed{name: "test", seed_type: "nixos", artifact: "/nix/store/xyz"}

      assert {:ok, []} = Seed.activate(seed, "boot")
    end
  end

  @tag :tmp_dir
  test "a service retries only the configured units after a successful native switch", %{
    tmp_dir: root
  } do
    payload = Path.join(root, "service-binary")
    File.write!(payload, "build one")
    {store_path, 0} = System.cmd("nix-store", ["--add", payload])
    artifact = String.trim(store_path)
    seed = %ClientSeed{name: "remote-name", seed_type: "service", artifact: artifact}
    sub = %SowerClient.Orchestration.Subscription{name: "local-name", seed_type: "service"}
    profile = Path.join([root, "service", "local-name", "profile"])
    File.mkdir_p!(Path.dirname(profile))
    File.write!(payload, "previous")
    {previous, 0} = System.cmd("nix-store", ["--add", payload])
    {_, 0} = System.cmd("nix-env", ["--profile", profile, "--set", String.trim(previous)])

    config = %SowerClient.Config{
      profiles_directory: root,
      systemd_scope: "user",
      retention: %{"local-name" => 1},
      restart_units: %{"local-name" => ["demo.service", "worker.service"]}
    }

    for {code, scope} <- [{1, "user"}, {0, "system"}] do
      cmd = fn
        "nix-env", args, opts ->
          System.cmd("nix-env", args, opts)

        "systemctl", args, _opts ->
          expected = if scope == "user", do: ["--user"], else: []
          unit = List.last(args)
          assert unit in ["demo.service", "worker.service"]
          assert args == expected ++ ["try-reload-or-restart", "--", unit]
          assert File.read_link!(profile) == "profile-2-link"
          assert File.read_link!(profile <> "-2-link") == artifact
          send(self(), {:service_action, unit})
          {"systemd result for #{unit}", if(unit == "demo.service", do: code, else: 0)}
      end

      result =
        Seed.activate_profile(seed, sub, %{config | systemd_scope: scope}, fn _ -> :ok end, cmd)

      assert_received {:service_action, "demo.service"}
      assert_received {:service_action, "worker.service"}
      refute_received {:service_action, _}

      if code == 0 do
        assert {:ok, lines} = result
        assert "systemd result for demo.service" in lines
        assert "systemd result for worker.service" in lines
        assert {:error, :enoent} = File.lstat(profile <> "-1-link")
      else
        assert File.read_link!(profile <> "-1-link") == String.trim(previous)
        assert {:error, 1, lines} = result
        assert Enum.any?(lines, &(&1 =~ "reload/restart failed for demo.service"))
        assert "systemd result for worker.service" in lines
      end
    end
  end

  @tag :tmp_dir
  test "generation enumeration and delete-command errors preserve a successful switch", %{
    tmp_dir: root
  } do
    payload = Path.join(root, "payload")
    File.write!(payload, "payload")
    {store, 0} = System.cmd("nix-store", ["--add", payload])
    seed = %ClientSeed{seed_type: "package", artifact: String.trim(store)}
    sub = %SowerClient.Orchestration.Subscription{name: "local", seed_type: "package"}

    config = %SowerClient.Config{
      profiles_directory: Path.relative_to(root, File.cwd!(), force: true),
      retention: %{"local" => 1}
    }

    {:ok, profile} = Garden.Profile.subscription_path(sub, root)

    switch = fn "nix-env", args, opts ->
      result = System.cmd("nix-env", args, opts)
      File.write!(profile <> "-9-link", "not a generation link")
      result
    end

    log =
      capture_log(fn ->
        assert {:ok, output} = Seed.activate_profile(seed, sub, config, fn _ -> :ok end, switch)
        assert Enum.any?(output, &String.contains?(&1, "Warning: generation retention failed"))
      end)

    assert log =~ "Generation retention failed"
    assert_selected_payload(profile, seed.artifact)

    File.rm!(profile <> "-9-link")
    File.ln_s!(seed.artifact, profile <> "-2-link")

    delete_error = fn
      "nix-env", ["--profile", ^profile, "--delete-generations" | _], _ ->
        :erlang.error(:e2big)

      executable, args, opts ->
        System.cmd(executable, args, opts)
    end

    log =
      capture_log(fn ->
        assert {:ok, lines} =
                 Seed.activate_profile(seed, sub, config, fn _ -> :ok end, delete_error)

        assert Enum.any?(lines, &String.contains?(&1, "Cannot run nix-env"))
      end)

    assert log =~ "Generation retention failed"
    assert_selected_payload(profile, seed.artifact)
  end

  defp assert_selected_payload(profile, artifact) do
    generation = Path.expand(File.read_link!(profile), Path.dirname(profile))
    assert File.read_link!(generation) == artifact

    assert {"payload", 0} =
             System.cmd("nix", [
               "--extra-experimental-features",
               "nix-command",
               "store",
               "cat",
               artifact
             ])
  end

  @tag :tmp_dir
  test "a failed profile switch never requests a service action", %{tmp_dir: root} do
    seed = %ClientSeed{
      seed_type: "service",
      artifact: "/nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-svc"
    }

    sub = %SowerClient.Orchestration.Subscription{name: "svc", seed_type: "service"}

    config = %SowerClient.Config{
      profiles_directory: root,
      restart_units: %{"svc" => ["svc.service"]}
    }

    assert {:error, 1, lines} =
             Seed.activate_profile(seed, sub, config, fn _ -> :ok end, fn "nix-env", _, _ ->
               {"switch failed\n", 1}
             end)

    assert "switch failed" in lines
  end

  # Helper functions for mock server

  defp start_mock_server(handler) do
    tmp_dir = Path.join(System.tmp_dir!(), "seed-test-#{:rand.uniform(100_000)}")
    socket_path = Path.join(tmp_dir, "activator.sock")
    File.mkdir_p!(tmp_dir)

    parent = self()

    pid =
      spawn_link(fn ->
        {:ok, listen_socket} =
          :gen_tcp.listen(0, [
            {:ifaddr, {:local, socket_path}},
            :binary,
            {:active, false},
            {:packet, :line},
            {:reuseaddr, true}
          ])

        send(parent, {:ready, socket_path})
        accept_loop(listen_socket, handler)
      end)

    receive do
      {:ready, path} -> {path, pid}
    after
      5000 -> raise "Mock server failed to start"
    end
  end

  defp accept_loop(listen_socket, handler) do
    case :gen_tcp.accept(listen_socket, 5000) do
      {:ok, client_socket} ->
        case :gen_tcp.recv(client_socket, 0, 5000) do
          {:ok, request_line} ->
            handler.(String.trim_trailing(request_line, "\n"), client_socket)
            :gen_tcp.close(client_socket)

          {:error, _reason} ->
            :gen_tcp.close(client_socket)
        end

        accept_loop(listen_socket, handler)

      {:error, :timeout} ->
        accept_loop(listen_socket, handler)

      {:error, _reason} ->
        :gen_tcp.close(listen_socket)
    end
  end

  defp stop_mock_server(pid) do
    if Process.alive?(pid) do
      Process.exit(pid, :shutdown)
    end
  end

  defp send_response(socket, response) do
    line = Jason.encode!(response) <> "\n"
    :gen_tcp.send(socket, line)
  end
end
