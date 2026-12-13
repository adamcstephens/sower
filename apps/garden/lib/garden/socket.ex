defmodule Garden.Socket do
  @moduledoc """
  Maintains the garden control channel, registration, authentication lifecycle,
  and local deployment dispatch.

  HTTP registration uses runtime Req defaults. WebSocket connections reuse the
  application settings established at boot or explicit configuration reload.
  Proxy failures preserve the existing identity.

  Deployment observers are correlated by request ID before submission, including
  pending-only requests. Workers report starts and results independently of server connectivity.
  """

  use Garden.ChannelClient, lobby_topic: "garden:lobby"

  require Logger

  alias Garden.Scheduler
  alias Garden.Socket.Lifecycle
  alias Garden.Storage
  alias SowerClient.Orchestration.DeploymentStatus
  alias SowerClient.Orchestration.GardenReport
  alias SowerClient.Orchestration.SeedDeploymentStatus

  def deploy(%SowerClient.Orchestration.Subscription{} = sub, opts \\ []) do
    force? = Keyword.get(opts, :force, false)
    trigger = Keyword.get(opts, :trigger, "manual")
    GenServer.cast(__MODULE__, {:deployment_request, sub, force?, trigger})
  end

  def observe_deployment(sub, %SowerClient.Admin.Deploy{} = command, timeout_ms) do
    case GenServer.whereis(__MODULE__) do
      nil ->
        {:error, :not_running}

      pid ->
        try do
          case GenServer.call(pid, {:observe_deployment, sub, command, self()}, timeout_ms) do
            {:ok, request_id} -> {:ok, request_id, pid}
            {:error, _} = error -> error
          end
        catch
          :exit, _ -> {:error, :unconfirmed}
        end
    end
  end

  def send_deployment_log(%SowerClient.Orchestration.SeedDeploymentLog{} = chunk) do
    case GenServer.whereis(__MODULE__) do
      nil ->
        {:error, :not_running}

      pid ->
        case Process.info(pid, :message_queue_len) do
          {:message_queue_len, count} when count < 16 ->
            try do
              GenServer.call(pid, {:deployment_log, chunk}, 100)
            catch
              :exit, _ -> {:error, :disconnected}
            end

          _ ->
            {:error, :busy}
        end
    end
  end

  @doc """
  Read the inflight deployments, keyed by deployment sid.

  Returns an empty map when the socket process is unavailable, so admin status
  works even while the socket is restarting.
  """
  def active_deployments do
    case GenServer.whereis(__MODULE__) do
      nil ->
        %{}

      _pid ->
        try do
          GenServer.call(__MODULE__, :active_deployments, 1_000)
        catch
          :exit, _ -> %{}
        end
    end
  end

  def pending_deployments do
    case GenServer.whereis(__MODULE__) do
      nil ->
        nil

      _pid ->
        try do
          GenServer.call(__MODULE__, :pending_deployments, 2_000)
        catch
          :exit, _ -> nil
        end
    end
  end

  @doc """
  Discard this garden's identity and enroll a new one.

  The only path that mints a new garden identity. The garden never does this to
  itself: a server that no longer knows this client leaves it retrying its
  existing registration until an operator runs this.
  """
  def reregister do
    case GenServer.whereis(__MODULE__) do
      nil -> {:error, :not_running}
      _pid -> GenServer.call(__MODULE__, :reregister, 30_000)
    end
  end

  @impl Slipstream
  def handle_call(
        {:deployment_log, chunk},
        _from,
        %{assigns: %{deployment_logs_supported: true}} = socket
      ) do
    result =
      case Map.get(socket.assigns, :private_topic) do
        topic when is_binary(topic) ->
          if joined?(socket, topic),
            do: push_message(socket, chunk),
            else: {:error, :disconnected}

        _ ->
          {:error, :disconnected}
      end

    {:reply, result, socket}
  end

  def handle_call({:deployment_log, _chunk}, _from, socket) do
    {:reply, {:error, :unsupported}, socket}
  end

  @impl Slipstream
  def handle_call(:active_deployments, _from, socket) do
    {:reply, socket.assigns.active_deployments, socket}
  end

  def handle_call(:pending_deployments, _from, socket) do
    pending =
      if Map.get(socket.assigns, :pending_deployments_supported, false) do
        with {:ok, ref} <-
               push_message(socket, %SowerClient.Orchestration.PendingDeploymentsRequest{}),
             {:ok, %{"pending_deployments" => pending}} <- await_reply(ref, 1_000) do
          pending
        else
          {:error, _reason} -> nil
        end
      end

    {:reply, pending, socket}
  end

  def handle_call(:reregister, _from, socket) do
    storage = Storage.read()

    Logger.warning(msg: "Operator requested re-registration", garden_sid: storage.garden_sid)

    cleared = %{storage | garden_sid: nil, oauth_credentials: nil, credentials_rejected_at: nil}

    case try_http_registration(cleared) do
      {:ok, _token} ->
        send(self(), :attempt_reconnect)
        {:reply, {:ok, Storage.read().garden_sid}, socket}

      {:error, reason} = err ->
        Logger.error(msg: "Operator re-registration failed", reason: inspect(reason))
        {:reply, err, socket}
    end
  end

  def handle_call(
        {:observe_deployment, sub, %SowerClient.Admin.Deploy{} = command, observer},
        _from,
        socket
      ) do
    garden_sid = Map.get(socket.assigns, :garden_sid)
    topic = if garden_sid, do: "garden:#{garden_sid}"

    if is_binary(topic) and joined?(socket, topic) do
      {:ok, request} = Lifecycle.build_deployment_request(get_in(sub.sid), command.force)
      monitor = Process.monitor(observer)

      case push_message(socket, request) do
        {:ok, ref} ->
          watch = %Garden.DeploymentWait.Watch{
            pid: observer,
            monitor: monitor,
            ref: ref,
            log_slots: if(command.logs, do: :atomics.new(1, signed: false))
          }

          watches =
            Map.put(Map.get(socket.assigns, :start_observers, %{}), request.request_id, watch)

          {:reply, {:ok, request.request_id}, assign(socket, :start_observers, watches)}

        {:error, reason} ->
          Process.demonitor(monitor, [:flush])
          {:reply, {:error, reason}, socket}
      end
    else
      {:reply, {:error, :disconnected}, socket}
    end
  end

  def handle_call(message, from, socket), do: super(message, from, socket)

  @impl Slipstream
  def handle_cast({:deployment_request, %{sid: sid}, force?, trigger}, socket) do
    {:ok, upgrade_request} = Lifecycle.build_deployment_request(sid, force?, trigger)
    {:ok, _ref} = push_message(socket, upgrade_request)

    {:noreply, socket}
  end

  @impl Slipstream
  def handle_cast(:report_seeds, socket) do
    subscriptions =
      Lifecycle.subscriptions_for_server(
        Map.get(Storage.read(), :subscriptions, []),
        Map.get(socket.assigns, :subscription_profile_types, [])
      )

    case Lifecycle.build_seed_report(subscriptions) do
      :no_profiles ->
        Logger.debug(
          msg: "No profiles found for any targets",
          subscription_count: length(subscriptions)
        )

      {:report, report} ->
        Logger.debug(
          msg: "Reporting seed profiles",
          profile_count: length(report.profiles),
          subscription_count: length(subscriptions)
        )

        {:ok, _ref} = push(socket, private_channel(socket), "garden:seeds:report", report)
    end

    {:noreply, socket}
  end

  @impl Slipstream
  def handle_cast(:report_garden, socket) do
    config = Garden.Config.get()

    report = %GardenReport{
      version: to_string(Application.spec(:garden, :vsn)),
      policy: config.policy || %{},
      timezone: config.timezone || Scheduler.get_timezone()
    }

    Logger.debug(msg: "Reporting garden facts", version: report.version)

    {:ok, _ref} = push_message(socket, report)

    {:noreply, socket}
  end

  @impl Slipstream
  def handle_cast({:seed_status, %SeedDeploymentStatus{} = status}, socket) do
    {:ok, _} = push(socket, private_channel(socket), SeedDeploymentStatus.event(), status)
    {:noreply, socket}
  end

  @impl Slipstream
  def handle_cast(:sync_subscriptions, socket) do
    config_subscriptions =
      Lifecycle.subscriptions_for_server(
        Garden.Config.get().subscriptions,
        Map.get(socket.assigns, :subscription_profile_types, [])
      )

    tz = if Enum.any?(config_subscriptions, & &1.schedule), do: Scheduler.get_timezone()

    config_subscriptions =
      Enum.map(config_subscriptions, fn sub ->
        if sub.schedule, do: %{sub | timezone: tz}, else: sub
      end)

    sync_payload = %{subscriptions: Enum.map(config_subscriptions, &Map.from_struct/1)}

    topic = private_channel(socket)
    {:ok, ref} = push(socket, topic, "subscriptions:sync", sync_payload)

    subscriptions =
      case await_reply(ref) do
        {:ok, %{"subscriptions" => registered}} ->
          Lifecycle.merge_subscriptions(config_subscriptions, registered)

        {:error, error} ->
          Logger.error(msg: "Failed to sync subscriptions", error: error)
          []
      end

    Scheduler.refresh_subscriptions(subscriptions)
    Garden.Storage.put(:subscriptions, subscriptions)

    Lifecycle.poll_on_connect_subscriptions(subscriptions)
    |> Enum.each(fn sub ->
      Task.Supervisor.start_child(Garden.TaskSupervisor, fn ->
        deploy(sub, trigger: "poll_on_connect")
      end)
    end)

    {:noreply, socket}
  end

  #
  # server
  #

  @impl Slipstream
  def handle_connect(socket) do
    Logger.info(
      msg: "Connected to websocket",
      authority: socket.channel_config.uri.authority,
      path: socket.channel_config.uri.path
    )

    socket = assign(socket, :reconnect_counter, 0)
    {:ok, join(socket, @lobby_topic)}
  end

  @impl Slipstream
  def init(_args) do
    case do_connect() do
      {:ok, socket} ->
        {:ok, assign(socket, :active_deployments, %{})}

      {:error, reason} ->
        Logger.warning(
          msg: "Initial connection failed, will retry",
          error: inspect(reason)
        )

        socket =
          new_socket()
          |> assign(:active_deployments, %{})
          |> assign(:reconnect_counter, 0)

        {:ok, schedule_reconnect(socket)}
    end
  end

  @impl Slipstream
  def handle_disconnect({:error, {:upgrade_failure, %{status_code: status}}} = reason, socket)
      when status in [403, 401] do
    Logger.warning(
      msg: "Server rejected connection, invalidating cached token",
      status: status,
      reason: inspect(reason)
    )

    invalidate_cached_token()
    notify_disconnected(socket)
    {:ok, schedule_reconnect(socket)}
  end

  def handle_disconnect(reason, socket) do
    Logger.warning(msg: "Disconnected from server socket", reason: inspect(reason))
    notify_disconnected(socket)
    {:ok, schedule_reconnect(socket)}
  end

  defp invalidate_cached_token do
    storage = Storage.read()

    case storage do
      %{oauth_credentials: %{access_token: _} = creds} ->
        updated_creds = Map.drop(creds, [:access_token, :token_issued_at, :expires_in])
        storage |> Map.put(:oauth_credentials, updated_creds) |> Storage.write()

      _ ->
        :ok
    end
  end

  defp schedule_reconnect(socket) do
    counter = Map.get(socket.assigns, :reconnect_counter, 0)

    backoff_times =
      Application.get_env(:garden, __MODULE__, [])
      |> Keyword.get(:reconnect_after_msec, Lifecycle.default_backoff())

    delay = Lifecycle.reconnect_delay(counter, backoff_times)

    Logger.info(msg: "Scheduling reconnect", delay_ms: delay, attempt: counter + 1)
    Process.send_after(self(), :attempt_reconnect, delay)

    assign(socket, :reconnect_counter, counter + 1)
  end

  defp do_connect(socket \\ nil) do
    with {:ok, config} <- build_connect_config(),
         {:ok, socket} <-
           if(socket, do: connect(socket, config), else: connect(config)) do
      {:ok, socket}
    else
      {:error, reason} -> {:error, reason}
    end
  end

  defp build_connect_config do
    with {:ok, token} <- resolve_connect_token() do
      config = Application.get_env(:garden, __MODULE__, [])
      uri = Keyword.fetch!(config, :uri)
      Logger.info(msg: "Connecting to server socket", endpoint: uri)

      auth_header = {"x-auth-token", token}
      uri = URI.to_string(uri)

      connect_config =
        config
        |> Keyword.put(:uri, uri)
        |> Keyword.update(:headers, [auth_header], fn headers ->
          [auth_header | headers]
        end)

      {:ok, connect_config}
    else
      {:error, reason} ->
        Logger.warning(msg: "Could not resolve connect token", reason: inspect(reason))
        {:error, reason}
    end
  end

  defp resolve_connect_token do
    storage = Storage.read()

    case storage do
      %{
        oauth_credentials: %{
          access_token: token,
          token_issued_at: issued_at,
          expires_in: expires_in
        },
        private_key_pem: private_key_pem
      }
      when is_binary(token) and is_binary(private_key_pem) ->
        if token_expired?(issued_at, expires_in) do
          try_reauthenticate_or_await_operator(storage)
        else
          Logger.debug(msg: "Using stored Boruta access token")
          {:ok, "boruta:#{token}"}
        end

      %{
        oauth_credentials: %{client_id: client_id},
        private_key_pem: private_key_pem
      }
      when is_binary(client_id) and is_binary(private_key_pem) ->
        try_reauthenticate_or_await_operator(storage)

      _ ->
        try_http_registration(storage)
    end
  end

  defp try_reauthenticate_or_await_operator(storage) do
    case try_reauthenticate(storage) do
      {:ok, _} = ok ->
        ok

      {:error, {:reauthentication_failed, reason}} = err ->
        case Lifecycle.rejection_action(reason) do
          :await_operator ->
            await_operator(storage, reason)

          :retry ->
            Logger.warning(
              msg: "Server rejected credentials, retrying existing registration",
              garden_sid: storage.garden_sid,
              reason: inspect(reason)
            )

            err
        end

      {:error, reason} = err ->
        Logger.warning(
          msg: "Reauthentication failed",
          garden_sid: storage.garden_sid,
          reason: inspect(reason)
        )

        err
    end
  end

  defp await_operator(storage, reason) do
    if is_nil(storage.credentials_rejected_at) do
      Logger.error(
        msg: "Server does not know this client, awaiting operator re-registration",
        garden_sid: storage.garden_sid,
        reason: inspect(reason)
      )

      Storage.put(:credentials_rejected_at, DateTime.utc_now() |> DateTime.to_iso8601())
    end

    {:error, {:credentials_rejected, :awaiting_operator}}
  end

  defp token_expired?(issued_at, expires_in)
       when is_integer(issued_at) and is_integer(expires_in) do
    System.system_time(:second) >= issued_at + expires_in
  end

  defp token_expired?(_, _), do: true

  defp try_reauthenticate(%{
         oauth_credentials: %{client_id: client_id},
         private_key_pem: private_key_pem
       })
       when is_binary(client_id) and is_binary(private_key_pem) do
    case Garden.Auth.request_token(client_id, private_key_pem) do
      {:ok, token_response} ->
        storage = Storage.read()

        updated_creds =
          (storage.oauth_credentials || %{})
          |> Map.merge(%{
            access_token: token_response.access_token,
            expires_in: token_response.expires_in,
            token_issued_at: System.system_time(:second)
          })

        %{storage | oauth_credentials: updated_creds, credentials_rejected_at: nil}
        |> Storage.write()

        Logger.debug(msg: "Reauthenticated via JWT assertion")
        {:ok, "boruta:#{token_response.access_token}"}

      {:error, reason} ->
        {:error, {:reauthentication_failed, reason}}
    end
  end

  defp try_reauthenticate(_), do: {:error, :no_credentials}

  defp try_http_registration(storage) do
    config = Garden.Config.get()
    {public_key_pem, storage} = Garden.Auth.ensure_keypair(storage)

    req =
      Req.new(
        base_url: "#{config.endpoint}/api/v1",
        auth: {:bearer, config.access_token},
        retry: false
      )

    case SowerClient.Registration.register(req, config.name, public_key_pem) do
      {:ok, %{garden_sid: garden_sid, client_id: client_id}} ->
        Logger.info(msg: "Registered via HTTP", garden_sid: garden_sid, client_id: client_id)

        oauth_creds = %{client_id: client_id}
        storage = %{storage | garden_sid: garden_sid, oauth_credentials: oauth_creds}

        case Garden.Auth.request_token(client_id, storage.private_key_pem) do
          {:ok, token_response} ->
            updated_creds =
              Map.merge(oauth_creds, %{
                access_token: token_response.access_token,
                expires_in: token_response.expires_in,
                token_issued_at: System.system_time(:second)
              })

            %{storage | oauth_credentials: updated_creds, credentials_rejected_at: nil}
            |> Storage.write()

            {:ok, "boruta:#{token_response.access_token}"}

          {:error, reason} ->
            Storage.write(storage)
            {:error, {:token_request_failed, reason}}
        end

      {:error, reason} ->
        Logger.warning(msg: "HTTP registration failed", reason: inspect(reason))
        {:error, {:registration_failed, reason}}
    end
  end

  defp schedule_reauthentication(socket, %{expires_in: expires_in})
       when is_integer(expires_in) do
    # Reauthenticate at 80% of TTL
    reauth_ms = trunc(expires_in * 0.8 * 1000)
    timer_ref = Process.send_after(self(), :reauthenticate, reauth_ms)

    Logger.debug(msg: "Scheduled reauthentication", reauth_in_seconds: div(reauth_ms, 1000))
    assign(socket, :reauth_timer, timer_ref)
  end

  defp schedule_reauthentication(socket, _), do: socket

  defp maybe_schedule_existing_reauth(socket, %{expires_in: _} = creds) do
    schedule_reauthentication(socket, creds)
  end

  defp maybe_schedule_existing_reauth(socket, _), do: socket

  @impl Slipstream
  def handle_join(@lobby_topic, %{"conn_sid" => conn_sid}, socket) do
    storage = Garden.Storage.read()
    garden_sid = storage.garden_sid

    Logger.info(msg: "Joined lobby, joining private channel", garden_sid: garden_sid)

    socket =
      socket
      |> assign(:conn_sid, conn_sid)
      |> assign(:garden_sid, garden_sid)
      |> maybe_schedule_existing_reauth(storage.oauth_credentials)
      |> join("garden:#{garden_sid}", %{
        direct_override: true,
        subscription_profile_types: SowerClient.Seed.subscription_profile_types()
      })

    {:ok, socket}
  end

  @impl Slipstream
  def handle_join("garden:" <> _sid = topic, %{"conn_sid" => conn_sid} = reply, socket) do
    Logger.info(msg: "Joined channel topic", topic: topic, conn_sid: conn_sid)

    cast(:sync_subscriptions)
    cast(:report_seeds)
    cast(:report_garden)

    socket =
      socket
      |> assign(:conn_sid, conn_sid)
      |> assign(:pending_deployments_supported, Map.get(reply, "pending_deployments", false))
      |> assign(:deployment_logs_supported, Map.get(reply, "deployment_logs", false))
      |> assign(
        :subscription_profile_types,
        SowerClient.Seed.negotiated_profile_types(reply["subscription_profile_types"])
      )

    {:ok, socket}
  end

  @impl Slipstream
  def handle_message(topic, "ping", %{"ref" => ref}, socket) do
    {:ok, _ref} = push(socket, topic, "pong", %{ref: ref})
    {:noreply, socket}
  end

  def handle_message(
        "garden:" <> topic,
        "deployment",
        payload,
        %{assigns: %{garden_sid: garden_sid}} = socket
      )
      when topic == garden_sid do
    case SowerClient.Orchestration.Deployment.cast(payload) do
      {:ok, deployment} ->
        case Lifecycle.receive_deployment(deployment, socket.assigns.active_deployments) do
          {:enqueue, active_deployments} ->
            notify_observer(socket, deployment.request_id, {:deployment, deployment})

            Logger.debug(
              msg: "Received deployment",
              request_id: deployment.request_id,
              deployment_sid: deployment.sid
            )

            send(self(), {:run_deployment, deployment.sid})
            {:ok, assign(socket, :active_deployments, active_deployments)}

          :duplicate ->
            Logger.debug(
              msg: "Ignoring duplicate deployment event",
              request_id: deployment.request_id,
              deployment_sid: deployment.sid
            )

            {:ok, socket}

          :skipped ->
            notify_observer(socket, deployment.request_id, {:deployment, deployment})

            Logger.info(
              msg: "Deployment skipped by server",
              request_id: deployment.request_id,
              deployment_sid: deployment.sid
            )

            {:ok, socket}
        end

      {:error, error} ->
        Logger.error(msg: "Error casting deployment", error: error)
        {:ok, socket}
    end
  end

  def handle_message(
        "garden:" <> topic,
        "deployment:error",
        payload,
        %{assigns: %{garden_sid: garden_sid}} = socket
      )
      when topic == garden_sid do
    notify_observer(socket, payload["request_id"], {:rejected, payload["reason"]})

    Logger.error(
      msg: "Deployment request failed",
      request_id: payload["request_id"],
      reason: payload["reason"]
    )

    {:ok, socket}
  end

  def handle_message(topic, message, _params, socket) do
    Logger.debug(msg: "Received unknown message", topic: topic, message: message)
    {:noreply, socket}
  end

  @impl Slipstream
  def handle_reply(ref, payload, socket) do
    Enum.each(Map.get(socket.assigns, :start_observers, %{}), fn {request_id, watch} ->
      if watch.ref == ref do
        event =
          case payload do
            {:ok, %{"no_pending" => true}} -> :empty
            :ok -> :accepted
            {:ok, _} -> :accepted
            {:error, %{"reason" => reason}} when is_binary(reason) -> {:rejected, reason}
            {:error, reason} when is_binary(reason) -> {:rejected, reason}
            {:error, reason} -> {:rejected, inspect(reason)}
            other -> {:rejected, inspect(other)}
          end

        send(watch.pid, {:deployment_wait, request_id, event})
      end
    end)

    {:noreply, socket}
  end

  @impl Slipstream
  def handle_info({:run_deployment, sid}, socket) do
    case Lifecycle.lookup_deployment(sid, socket.assigns.active_deployments) do
      :not_found ->
        Logger.warning(msg: "Deployment not found", sid: sid)
        {:noreply, socket}

      {:ok, deployment} ->
        observer = get_in(socket.assigns, [:start_observers, deployment.request_id])

        _ =
          push_message(
            socket,
            DeploymentStatus.cast!(%{
              deployment_sid: deployment.sid,
              status: :acknowledged
            })
          )

        case Task.Supervisor.start_child(Garden.TaskSupervisor, fn ->
               execute_deployment(deployment, observer)
             end) do
          {:ok, pid} ->
            notify_observer(socket, deployment.request_id, {:running, pid})

          {:error, reason} ->
            notify_observer(
              socket,
              deployment.request_id,
              {:rejected, "Could not start deployment: #{inspect(reason)}"}
            )

            send(self(), {:deployment_completed, deployment.sid, :failure})
        end

        {:noreply, socket}
    end
  end

  def handle_info({:deployment_completed, sid, result}, socket) do
    case Lifecycle.complete_deployment(sid, result, socket.assigns.active_deployments) do
      :not_found ->
        Logger.warning(msg: "Deployment not found during completion", sid: sid)
        {:noreply, socket}

      {:ok, deployment_result, active_deployments} ->
        {:ok, _result_ref} = push_message(socket, deployment_result)

        cast(:report_seeds)
        send(self(), :check_pending_reload)

        {:noreply, assign(socket, :active_deployments, active_deployments)}
    end
  end

  def handle_info({:DOWN, monitor, :process, _pid, _reason}, socket) do
    watches =
      Map.reject(Map.get(socket.assigns, :start_observers, %{}), fn {_id, watch} ->
        watch.monitor == monitor
      end)

    {:noreply, assign(socket, :start_observers, watches)}
  end

  def handle_info(:attempt_reconnect, socket) do
    case do_connect(socket) do
      {:ok, socket} ->
        {:noreply, socket}

      {:error, reason} ->
        Logger.warning(msg: "Reconnect attempt failed", error: inspect(reason))
        {:noreply, schedule_reconnect(socket)}
    end
  end

  def handle_info(:reauthenticate, socket) do
    storage = Storage.read()

    case storage do
      %{oauth_credentials: %{client_id: client_id}, private_key_pem: private_key_pem}
      when is_binary(client_id) and is_binary(private_key_pem) ->
        case Garden.Auth.request_token(client_id, private_key_pem) do
          {:ok, token_response} ->
            updated_creds =
              storage.oauth_credentials
              |> Map.merge(%{
                access_token: token_response.access_token,
                expires_in: token_response.expires_in,
                token_issued_at: System.system_time(:second)
              })

            storage |> Map.put(:oauth_credentials, updated_creds) |> Storage.write()
            Logger.info(msg: "Reauthenticated via JWT assertion")
            {:noreply, schedule_reauthentication(socket, updated_creds)}

          {:error, _} ->
            Logger.warning(msg: "Reauthentication failed, retrying in 60s")
            Process.send_after(self(), :reauthenticate, 60_000)
            {:noreply, socket}
        end

      _ ->
        {:noreply, socket}
    end
  end

  def handle_info(:check_pending_reload, socket) do
    if Lifecycle.should_reload?(socket.assigns.active_deployments, &Garden.take_pending_reload/0) do
      reload_garden_service()
    end

    {:noreply, socket}
  end

  defp execute_deployment(%SowerClient.Orchestration.Deployment{} = deployment, observer) do
    result =
      try do
        Garden.Deployer.run(
          deployment,
          get_in(observer.pid),
          Garden.DeploymentWait.log_sender(
            get_in(observer.pid),
            deployment.request_id,
            get_in(observer.log_slots)
          )
        )
      catch
        kind, reason ->
          Logger.error(
            msg: "Deployment task crashed",
            deployment_sid: deployment.sid,
            error: Exception.format(kind, reason, __STACKTRACE__)
          )

          if observer do
            send(
              observer.pid,
              {:deployment_wait, deployment.request_id,
               {:rejected, Exception.format_banner(kind, reason)}}
            )
          end

          :failure
      end

    send(__MODULE__, {:deployment_completed, deployment.sid, result})
  end

  defp notify_observer(socket, request_id, event) do
    case get_in(socket.assigns, [:start_observers, request_id]) do
      nil -> :ok
      watch -> send(watch.pid, {:deployment_wait, request_id, event})
    end
  end

  defp notify_disconnected(socket) do
    Enum.each(Map.get(socket.assigns, :start_observers, %{}), fn {request_id, watch} ->
      send(watch.pid, {:deployment_wait, request_id, :disconnected})
    end)
  end

  def private_channel(_socket) do
    "garden:#{Storage.read().garden_sid}"
  end

  def reload_garden_service do
    Logger.info(msg: "Restarting sower-garden service")

    # XDG_RUNTIME_DIR is set by systemd for user services; in that case the
    # unit lives on the user bus, not the system bus.
    bus_args =
      if System.get_env("XDG_RUNTIME_DIR"), do: ["--user"], else: []

    case System.cmd(
           "busctl",
           bus_args ++
             [
               "call",
               "org.freedesktop.systemd1",
               "/org/freedesktop/systemd1",
               "org.freedesktop.systemd1.Manager",
               "RestartUnit",
               "ss",
               "sower-garden.service",
               "replace"
             ],
           stderr_to_stdout: true
         ) do
      {output, 0} ->
        Logger.debug(msg: "Successfully restarted sower-garden service")
        {:ok, output}

      {error, _code} ->
        Logger.error(msg: "Failed to restart sower-garden via busctl", error: error)
        {:error, error}
    end
  end
end
