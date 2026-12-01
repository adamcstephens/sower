defmodule Sower.Orchestration.Deployment do
  @moduledoc """
  Authorizes, persists, and dispatches garden deployments.

  Pending plans select manually permitted subscriptions not already successful or
  inflight. Managed profiles retain independent subscription destinations even
  when they share a seed. Empty selectors select only pending work.
  """

  use Sower.Schema
  use Flop.Schema
  import Ecto.Changeset
  import Ecto.Query, warn: false

  alias Sower.Repo
  alias Sower.Accounts.User
  alias Sower.Orchestration
  alias Sower.Orchestration.{DeploymentEvent, DeploymentPubSub, Garden, Seed, Subscription}

  require Logger

  @default_stale_after_seconds 2 * 60 * 60
  @default_stale_batch_size 100

  @derive {Jason.Encoder, only: [:sid]}
  @derive {Phoenix.Param, key: :sid}

  @flop_options [
    filterable: [:state, :result, :garden_name],
    sortable: [:state, :result, :deployed_at, :inserted_at],
    default_limit: 20,
    default_order: %{
      order_by: [:inserted_at],
      order_directions: [:desc]
    },
    adapter_opts: [
      join_fields: [
        garden_name: [binding: :garden, field: :name, ecto_type: :string]
      ]
    ]
  ]

  schema "deployments" do
    field :sid, SowerClient.Sid, autogenerate: true
    field :org_id, Ecto.UUID

    belongs_to :garden, Garden
    belongs_to :parent_deployment, __MODULE__
    has_many :retries, __MODULE__, foreign_key: :parent_deployment_id
    has_many :events, Orchestration.DeploymentEvent

    many_to_many :subscriptions, Subscription, join_through: Orchestration.SubscriptionDeployment

    has_many :seed_deployments, Orchestration.SeedDeployment
    many_to_many :seeds, Seed, join_through: Orchestration.SeedDeployment

    field :deployed_at, :utc_datetime
    field :result, Ecto.Enum, values: [:success, :failure, :partial]

    field :state, Ecto.Enum,
      values: [:created, :dispatched, :acknowledged, :completed, :stale, :canceled],
      default: :created

    field :last_dispatched_at, :utc_datetime_usec
    field :content_hash, :string
    field :retry_ordinal, :integer
    field :direct_action, :string
    field :direct_override, :boolean, default: false

    timestamps()
  end

  @doc false
  def changeset(deployment, attrs) do
    deployment
    |> cast(attrs, [
      :deployed_at,
      :result,
      :state,
      :last_dispatched_at,
      :garden_id,
      :content_hash,
      :parent_deployment_id,
      :retry_ordinal,
      :direct_action,
      :direct_override
    ])
    |> put_deployment_seeds(attrs, deployment)
    |> put_assoc(:subscriptions, Map.get(attrs, :subscriptions, deployment.subscriptions))
    |> validate_number(:retry_ordinal, greater_than: 0)
    |> validate_required([])
  end

  defp put_deployment_seeds(changeset, attrs, _deployment) do
    cond do
      Map.has_key?(attrs, :seed_deployments) ->
        put_assoc(changeset, :seed_deployments, attrs.seed_deployments)

      Map.has_key?(attrs, :seeds) ->
        put_assoc(changeset, :seeds, attrs.seeds)

      true ->
        changeset
    end
  end

  # CRUD

  def list_deployments do
    query =
      from(r in __MODULE__,
        order_by: [
          desc: fragment("? IS NULL", r.deployed_at),
          desc: r.deployed_at,
          desc: r.inserted_at
        ]
      )

    Repo.all(query)
  end

  def list_flop(params \\ %{}) do
    query = from(d in __MODULE__, join: g in assoc(d, :garden), as: :garden)

    case Flop.validate_and_run(query, params, for: __MODULE__) do
      {:ok, {deployments, meta}} ->
        {:ok, {Repo.preload(deployments, [:garden, :events]), meta}}

      {:error, meta} ->
        {:error, meta}
    end
  end

  def list_deployments(%Garden{} = garden, opts \\ []) do
    limit = Keyword.get(opts, :limit, 10)

    from(d in __MODULE__,
      where: d.garden_id == ^garden.id,
      order_by: [desc: d.inserted_at],
      limit: ^limit
    )
    |> Repo.all()
  end

  def list_unresolved_deployments_for_garden(%Garden{} = garden, opts \\ []) do
    limit = Keyword.get(opts, :limit)

    query =
      from(d in __MODULE__,
        where: d.garden_id == ^garden.id and d.state in [:created, :dispatched, :acknowledged],
        order_by: [
          asc: fragment("COALESCE(?, ?)", d.last_dispatched_at, d.inserted_at),
          asc: d.inserted_at
        ]
      )

    query =
      if is_integer(limit) and limit > 0 do
        from(d in query, limit: ^limit)
      else
        query
      end

    query
    |> Repo.all()
    |> Repo.preload([:subscriptions, seeds: [:tags]])
  end

  def get_deployment!(id), do: Repo.get!(__MODULE__, id)

  def get_deployment_sid!(sid), do: Repo.get_by!(__MODULE__, sid: sid)

  def get_deployment_sid(sid), do: Repo.get_by(__MODULE__, sid: sid)

  def get_deployment_detail(sid) do
    case get_deployment_sid(sid) do
      nil -> nil
      deployment -> Repo.preload(deployment, [:garden, seed_deployments: :seed])
    end
  end

  def create_deployment(attrs \\ %{}) do
    result =
      %__MODULE__{
        org_id: Repo.get_org_id(),
        sid: SowerClient.Sid.generate("dply")
      }
      |> changeset(attrs)
      |> Repo.insert()

    case result do
      {:ok, deployment} ->
        DeploymentPubSub.broadcast_deployment_change(deployment, :created)

      {:error, _} = error ->
        error
    end
  end

  def update_deployment(%__MODULE__{} = deployment, attrs) do
    result =
      Repo.transaction(fn ->
        locked =
          from(d in __MODULE__, where: d.id == ^deployment.id, lock: "FOR UPDATE")
          |> Repo.one!()
          |> Repo.preload([:seeds, :subscriptions])

        changeset = changeset(locked, attrs)

        if locked.state in [:completed, :stale, :canceled] and
             get_field(changeset, :state) in [:created, :dispatched, :acknowledged] do
          Repo.rollback(:deployment_terminal)
        end

        case Repo.update(changeset) do
          {:ok, updated} ->
            if updated.state in [:completed, :stale, :canceled] do
              Orchestration.DeploymentLog.delete_for_deployment(updated)
            end

            updated

          {:error, changeset} ->
            Repo.rollback(changeset)
        end
      end)

    case result do
      {:ok, updated_deployment} ->
        DeploymentPubSub.broadcast_deployment_change(updated_deployment, :updated)

      {:error, _} = error ->
        error
    end
  end

  def delete_deployment(%__MODULE__{} = deployment) do
    Repo.delete(deployment)
  end

  def change_deployment(%__MODULE__{} = deployment, attrs \\ %{}) do
    changeset(deployment, attrs)
  end

  # Retry

  def retry_deployment(%__MODULE__{} = deployment, user_id) when is_integer(user_id) do
    Repo.transaction(fn ->
      user = Repo.get(User, user_id, skip_org_id: true)

      if is_nil(user) do
        Repo.rollback(:unauthorized)
      end

      deployment =
        from(d in __MODULE__, where: d.id == ^deployment.id, lock: "FOR UPDATE")
        |> Repo.one()
        |> Repo.preload([:seeds, :subscriptions, :seed_deployments])

      cond do
        is_nil(deployment) ->
          Repo.rollback(:deployment_not_found)

        user.org_id != deployment.org_id ->
          Repo.rollback(:unauthorized)

        deployment.result not in [:success, :failure] ->
          Repo.rollback(:deployment_not_retryable)

        Enum.any?(deployment.seed_deployments, & &1.profile_name) and
            not Garden.managed_profiles_supported?(Repo.get!(Garden, deployment.garden_id)) ->
          Repo.rollback(:garden_upgrade_required)

        true ->
          retry_in_progress? =
            from(d in __MODULE__,
              where:
                d.parent_deployment_id == ^deployment.id and
                  d.state in [:created, :dispatched, :acknowledged],
              limit: 1,
              select: d.id
            )
            |> Repo.one()

          if retry_in_progress? do
            Repo.rollback(:retry_in_progress)
          else
            max_retry_ordinal =
              from(d in __MODULE__,
                where: d.parent_deployment_id == ^deployment.id,
                select: max(d.retry_ordinal)
              )
              |> Repo.one() || 0

            attrs = %{
              garden_id: deployment.garden_id,
              content_hash: deployment.content_hash,
              seed_deployments:
                Enum.map(deployment.seed_deployments, fn row ->
                  %Orchestration.SeedDeployment{
                    seed_id: row.seed_id,
                    subscription_sid: row.subscription_sid,
                    profile_name: row.profile_name
                  }
                end),
              direct_action: deployment.direct_action,
              direct_override: deployment.direct_override,
              subscriptions: deployment.subscriptions,
              parent_deployment_id: deployment.id,
              retry_ordinal: max_retry_ordinal + 1,
              last_dispatched_at: DateTime.utc_now(),
              state: :dispatched
            }

            case create_deployment(attrs) do
              {:ok, retry_deployment} ->
                DeploymentEvent.record_event(retry_deployment, :created, :user_retry, user.sid)

                retry_deployment =
                  Repo.preload(retry_deployment, [:garden, :subscriptions, seeds: [:tags]])

                request_id = SowerClient.Sid.generate("req")

                SowerWeb.Endpoint.broadcast(
                  "garden:#{retry_deployment.garden.sid}",
                  "deployment",
                  deployment_event_payload(retry_deployment, request_id)
                )

                retry_deployment

              {:error, changeset} ->
                Repo.rollback(changeset)
            end
          end
      end
    end)
  end

  # Reconcile

  def reconcile_deployments_on_connect(%Garden{} = garden, opts \\ []) do
    now = Keyword.get(opts, :now, DateTime.utc_now())

    # 1. Gather what needs attention
    overdue = Subscription.catch_up_overdue_schedules(garden, now: now)
    overdue_sub_ids = MapSet.new(overdue, & &1.id)
    unresolved = list_unresolved_deployments_for_garden(garden)

    unresolved =
      Enum.filter(unresolved, fn deployment ->
        deployment = Repo.preload(deployment, :seed_deployments)

        Enum.all?(deployment.seed_deployments, fn row ->
          if row.profile_name do
            sub = Subscription.get_subscription_sid(row.subscription_sid)

            Garden.managed_profiles_supported?(garden) and not is_nil(sub)
          else
            true
          end
        end)
      end)

    # 2. Partition unresolved: replay those not superseded, cancel those that are
    {to_cancel, to_replay} =
      Enum.split_with(unresolved, fn deployment ->
        deployment.subscriptions
        |> Enum.any?(fn sub -> MapSet.member?(overdue_sub_ids, sub.id) end)
      end)

    Enum.each(to_cancel, fn deployment ->
      update_deployment(deployment, %{state: :canceled, result: :failure})
      DeploymentEvent.record_event(deployment, :canceled, :superseded, garden.sid)
    end)

    to_replay =
      Enum.filter(to_replay, fn deployment ->
        if deployment.direct_override do
          case authorize_direct_override(garden, deployment.direct_action) do
            {:ok, _, :direct_override} ->
              true

            {:error, :garden_upgrade_required} ->
              Logger.warning(
                msg: "Deferring override replay until garden supports overrides",
                garden_sid: garden.sid,
                deployment_sid: deployment.sid
              )

              false
          end
        else
          true
        end
      end)

    # 3. Replay valid unresolved deployments
    mark_deployments_dispatched(to_replay, now)

    Enum.each(to_replay, fn deployment ->
      request_id = SowerClient.Sid.generate("req")
      payload = deployment_event_payload(deployment, request_id)
      SowerWeb.Endpoint.broadcast("garden:#{garden.sid}", "deployment", payload)
    end)

    # 4. Deploy fresh for all overdue subscriptions. A denial (policy window
    #    closed, confirmation required, garden missing) is an expected outcome,
    #    not an error — log it and skip so the subscription stays overdue for the
    #    next in-window connect, and a denied subscription never starves a
    #    deployable sibling in the same batch.
    overdue_pids =
      Enum.flat_map(overdue, fn sub ->
        case deploy_subscription(sub, actor_sid: garden.sid, event_reason: :schedule_triggered) do
          {:ok, _request_id, pid} ->
            [pid]

          {:error, reason} ->
            Logger.info(
              msg: "Skipping overdue scheduled deployment",
              garden_sid: garden.sid,
              subscription_sid: sub.sid,
              reason: to_string(reason)
            )

            []
        end
      end)

    Enum.each(overdue_pids, fn pid ->
      ref = Process.monitor(pid)

      receive do
        {:DOWN, ^ref, :process, ^pid, _reason} -> :ok
      end
    end)

    if to_replay != [] or overdue != [] or to_cancel != [] do
      Logger.info(
        msg: "Reconciled deployments on connect",
        garden_sid: garden.sid,
        replayed_count: length(to_replay),
        cancelled_count: length(to_cancel),
        overdue_count: length(overdue)
      )
    end

    {:ok, %{replayed: to_replay, cancelled: to_cancel, overdue: overdue}}
  end

  # Seed matching

  def match_seed(%Subscription{} = subscription) do
    tags =
      Enum.map(subscription.rules || [], fn rule ->
        %{key: rule.key, value: rule.value}
      end)

    Seed.latest(subscription.seed_name, subscription.seed_type, tags)
  end

  def match_seed(%Subscription{} = subscription, seed_sid) do
    tags =
      Enum.map(subscription.rules || [], fn rule ->
        %{key: rule.key, value: rule.value}
      end)

    subscription.seed_name
    |> Seed.list_matching(subscription.seed_type, tags, sid: seed_sid, limit: 1)
    |> List.first()
  end

  def list_matching_seeds(%Subscription{} = subscription, limit \\ 10) do
    tags =
      Enum.map(subscription.rules || [], fn rule ->
        %{key: rule.key, value: rule.value}
      end)

    Seed.list_matching(subscription.seed_name, subscription.seed_type, tags, limit: limit)
  end

  @doc """
  Returns the newest matching seeds permitted for manual deployment and not current or inflight.
  This only reads deployment state; it does not create, dispatch, or cancel deployments.
  """
  def pending_seeds(%Garden{} = garden) do
    garden
    |> pending_plan()
    |> Enum.map(fn {_subscription, seed} -> seed end)
    |> Enum.uniq_by(& &1.id)
  end

  defp pending_plan(%Garden{} = garden) do
    now = DateTime.utc_now()

    deployed_destinations =
      from(d in __MODULE__,
        join: sd in assoc(d, :seed_deployments),
        where:
          d.garden_id == ^garden.id and
            (sd.result == :success or d.result == :success or
               d.state in [:created, :dispatched, :acknowledged]),
        select: {sd.seed_id, sd.subscription_sid, sd.profile_name}
      )
      |> Repo.all()
      |> MapSet.new(fn
        {seed_id, _, nil} -> seed_id
        {seed_id, subscription_sid, _} -> {seed_id, subscription_sid}
      end)

    from(s in Subscription,
      where: s.garden_id == ^garden.id,
      order_by: [asc: s.inserted_at, asc: s.id]
    )
    |> Repo.all()
    |> Enum.filter(fn subscription ->
      match?(
        {:allow, _},
        SowerClient.Orchestration.Subscription.Policy.evaluate(
          subscription.policy,
          :manual,
          now,
          subscription.seed_type,
          subscription.timezone
        )
      )
    end)
    |> Enum.flat_map(fn subscription ->
      case match_seed(subscription) do
        nil ->
          []

        seed ->
          if MapSet.member?(deployed_destinations, pending_destination(subscription, seed)),
            do: [],
            else: [{subscription, seed}]
      end
    end)
    |> Enum.uniq_by(fn {subscription, seed} -> pending_destination(subscription, seed) end)
  end

  defp pending_destination(%Subscription{seed_type: type} = subscription, seed)
       when type in ["package", "devshell"],
       do: {seed.id, subscription.sid}

  defp pending_destination(%Subscription{}, seed), do: seed.id

  # Deployment request handling

  def deploy_subscription(%Subscription{} = sub, opts \\ []) do
    alias SowerClient.Orchestration.Subscription.Policy

    subscription = Repo.preload(sub, :garden)

    case subscription.garden do
      nil ->
        {:error, :garden_not_found}

      %Garden{} = garden ->
        event_reason = Keyword.get(opts, :event_reason)
        trigger = if event_reason, do: Policy.trigger_for_reason(event_reason), else: :manual
        now = DateTime.utc_now()

        decision =
          case Keyword.get(opts, :action) do
            nil ->
              Policy.evaluate(
                subscription.policy,
                trigger,
                now,
                subscription.seed_type,
                subscription.timezone
              )

            action ->
              Policy.evaluate_action(
                subscription.policy,
                action,
                trigger,
                now,
                subscription.seed_type,
                subscription.timezone
              )
          end

        case decision do
          {:allow, action} ->
            case resolve_seed(subscription, opts) do
              {:ok, opts} ->
                opts =
                  if subscription.seed_type in ["package", "devshell"] and
                       Keyword.get(opts, :action),
                     do: Keyword.put(opts, :direct_action, to_string(action)),
                     else: opts

                request_id = Keyword.get(opts, :request_id) || SowerClient.Sid.generate("req")

                {:ok, request_id, pid} =
                  process_deployment(request_id, [subscription], garden, opts)

                {:ok, request_id, pid}

              {:error, reason} ->
                {:error, reason}
            end

          {:confirm, _action} ->
            {:error, :confirmation_required}

          :deny ->
            {:error, :policy_denied}
        end
    end
  end

  @doc """
  Deploy a seed straight at a garden, bypassing subscription matching.

  The requested action defaults to `activate` and is authorized by the garden's
  own policy under the `direct` trigger, or by an explicit break-glass override
  carrying an action and reason. Overrides require every live garden connection
  to advertise support, and never bypass seed/action compatibility. A subscription
  matching the seed's name and type is linked when one exists, for history and
  dedupe only.
  """
  def deploy_direct(%Garden{} = garden, %Seed{} = seed, opts \\ []) do
    if seed.seed_type in ["package", "devshell"] do
      {:error, :subscription_required}
    else
      do_deploy_direct(garden, seed, opts)
    end
  end

  defp do_deploy_direct(%Garden{} = garden, %Seed{} = seed, opts) do
    case authorize_direct(garden, seed, opts) do
      {:ok, action, event_reason} ->
        subscription = Subscription.find_for_garden_seed(garden, seed.name, seed.seed_type)

        seed_deploys = [
          %SowerClient.Orchestration.SeedDeployment{
            seed: seed,
            subscription_sid: get_in(subscription.sid),
            action: to_string(action),
            override: event_reason == :direct_override
          }
        ]

        opts =
          opts
          |> Keyword.put(:event_reason, event_reason)
          |> Keyword.put(:note, Keyword.get(opts, :reason))
          |> Keyword.put(:direct_action, to_string(action))
          |> Keyword.put(:direct_override, event_reason == :direct_override)

        request_id = SowerClient.Sid.generate("req")

        case dispatch_seed_deploys(
               request_id,
               garden.id,
               seed_deploys,
               List.wrap(subscription),
               opts
             ) do
          {:ok, deployment} ->
            SowerWeb.Endpoint.broadcast(
              "garden:#{garden.sid}",
              "deployment",
              Map.from_struct(deployment)
            )

            {:ok, deployment}

          {:error, _} = error ->
            error
        end

      {:error, _} = error ->
        error
    end
  end

  defp authorize_direct(%Garden{} = garden, %Seed{} = seed, opts) do
    alias SowerClient.Orchestration.Subscription.Policy

    override? = Keyword.get(opts, :override, false)
    requested_action = Keyword.get(opts, :action)
    action = requested_action || "activate"
    supported_actions = Map.get(Policy.actions_by_seed_type(), seed.seed_type, [])

    cond do
      override? and is_nil(requested_action) ->
        {:error, :override_action_required}

      override? and is_nil(Keyword.get(opts, :reason)) ->
        {:error, :override_reason_required}

      to_string(action) not in supported_actions ->
        {:error, :unsupported_action}

      override? ->
        authorize_direct_override(garden, action)

      true ->
        case Policy.evaluate_action(
               garden.policy,
               action,
               :direct,
               DateTime.utc_now(),
               seed.seed_type,
               garden.timezone
             ) do
          {:allow, action} -> {:ok, action, :direct_triggered}
          {:confirm, _action} -> {:error, :confirmation_required}
          :deny -> {:error, :policy_denied}
        end
    end
  end

  defp authorize_direct_override(%Garden{} = garden, action) do
    case SowerWeb.Presence.get_by_key("garden:presence", garden.sid) do
      %{metas: [_ | _] = metas} ->
        if Enum.all?(metas, &match?(%{direct_override: true}, &1)) do
          {:ok, action, :direct_override}
        else
          {:error, :garden_upgrade_required}
        end

      _ ->
        {:error, :garden_upgrade_required}
    end
  end

  def request_deployment(%SowerClient.Orchestration.DeploymentRequest{} = request) do
    with {:ok, subs} <- validate_request_subscriptions(request.subscription_sids) do
      do_deployment(request.request_id, subs, force: request.force)
    else
      {:error, _} = err ->
        Logger.error(msg: "Failed to process deployment request", error: IO.inspect(err))
        {:error, :unknown_error}
    end
  end

  def handle_deployment_request(
        %SowerClient.Orchestration.DeploymentRequest{subscription_sids: []} = request,
        %Garden{} = garden
      ) do
    case pending_plan(garden) do
      [] ->
        {:ok, :no_pending}

      plan ->
        subscriptions = Enum.map(plan, fn {subscription, _seed} -> subscription end)

        seed_deployments =
          Enum.map(plan, fn {subscription, seed} ->
            %SowerClient.Orchestration.SeedDeployment{
              seed: seed,
              subscription_sid: subscription.sid,
              profile_name:
                if(subscription.seed_type in ["package", "devshell"], do: subscription.name)
            }
          end)

        process_deployment(request.request_id, subscriptions, garden,
          seed_deployments: seed_deployments,
          actor_sid: garden.sid,
          event_reason: :realtime_triggered
        )
    end
  end

  def handle_deployment_request(
        %SowerClient.Orchestration.DeploymentRequest{} = request,
        garden
      ) do
    with {:ok, subscriptions} <- validate_deployment_request(request, garden.id),
         {:ok, request_id, pid} <-
           process_deployment(request.request_id, subscriptions, garden,
             force: request.force,
             actor_sid: garden.sid,
             event_reason: :realtime_triggered
           ) do
      {:ok, request_id, pid}
    else
      {:error, _} = error -> error
    end
  end

  def process_deployment(request_id, subscriptions, %Garden{} = garden, opts \\ []) do
    {:ok, pid} =
      Task.Supervisor.start_child(Sower.TaskSupervisor, fn ->
        Repo.put_org_id(garden.org_id)

        Logger.info(
          msg: "Deployment processing started",
          request_id: request_id,
          garden_id: garden.id
        )

        case do_deployment(request_id, subscriptions, opts) do
          {:ok, deployment} ->
            Logger.info(
              msg: "Deployment broadcast successful",
              request_id: request_id,
              deployment_sid: deployment.sid,
              skipped: deployment.skipped
            )

            SowerWeb.Endpoint.broadcast(
              "garden:#{garden.sid}",
              "deployment",
              Map.from_struct(deployment)
            )

          {:error, reason} ->
            error =
              case reason do
                value when is_atom(value) or is_binary(value) -> to_string(value)
                value -> inspect(value)
              end

            Logger.error(
              msg: "Deployment processing failed",
              request_id: request_id,
              reason: error
            )

            SowerWeb.Endpoint.broadcast(
              "garden:#{garden.sid}",
              "deployment:error",
              %{request_id: request_id, reason: error}
            )
        end
      end)

    {:ok, request_id, pid}
  end

  def record_deployment_status(%SowerClient.Orchestration.DeploymentStatus{} = status) do
    case get_deployment_sid(status.deployment_sid) do
      nil ->
        {:error, :deployment_not_found}

      deploy ->
        update_deployment(deploy, %{state: status.status})
    end
  end

  def record_deployment(%SowerClient.Orchestration.DeploymentResult{} = result) do
    case get_deployment_sid(result.deployment_sid) do
      nil ->
        {:error, :deployment_not_found}

      deploy ->
        update_deployment(deploy, %{
          deployed_at: result.deployed_at,
          result: result.result,
          state: :completed
        })
    end
  end

  # Stale deployment finalization

  def finalize_stale_deployments(opts \\ []) do
    now = Keyword.get(opts, :now, DateTime.utc_now())
    stale_after_seconds = Keyword.get(opts, :stale_after_seconds, stale_after_seconds())
    batch_size = Keyword.get(opts, :batch_size, stale_batch_size())

    if stale_after_seconds <= 0 or batch_size <= 0 do
      {:ok, 0}
    else
      cutoff = DateTime.add(now, -stale_after_seconds, :second)

      stale_deployments =
        from(d in __MODULE__,
          where: d.state in [:created, :dispatched, :acknowledged],
          where: fragment("COALESCE(?, ?) <= ?", d.last_dispatched_at, d.inserted_at, ^cutoff),
          order_by: [
            asc: fragment("COALESCE(?, ?)", d.last_dispatched_at, d.inserted_at),
            asc: d.inserted_at
          ],
          limit: ^batch_size
        )
        |> Repo.all(skip_org_id: true)

      finalized =
        Enum.reduce(stale_deployments, 0, fn deployment, acc ->
          case finalize_stale_deployment(deployment, now) do
            {:ok, _} -> acc + 1
            _ -> acc
          end
        end)

      if finalized > 0 do
        Logger.info(
          msg: "Finalized stale deployments",
          stale_after_seconds: stale_after_seconds,
          batch_size: batch_size,
          finalized_count: finalized
        )
      end

      {:ok, finalized}
    end
  end

  # Cancel stale deployments for subscriptions

  def cancel_stale_for_subscriptions(subscription_ids) when is_list(subscription_ids) do
    stale_deployments =
      from(d in __MODULE__,
        join: sd in "subscriptions_deployments",
        on: sd.deployment_id == d.id,
        where: sd.subscription_id in ^subscription_ids,
        where: d.state == :stale,
        distinct: true
      )
      |> Repo.all()

    Enum.reduce(stale_deployments, 0, fn deployment, acc ->
      case update_deployment(deployment, %{state: :canceled}) do
        {:ok, _} ->
          DeploymentEvent.record_event(deployment, :canceled, :stale, "system")
          acc + 1

        _ ->
          acc
      end
    end)
  end

  # Private helpers

  defp validate_request_subscriptions(sids) when is_list(sids) and length(sids) > 0 do
    subs = Subscription.get_subscription_sids(sids)
    subs = Repo.preload(subs, :garden)

    if subs == [] do
      {:error, :subscription_not_found}
    else
      {:ok, subs}
    end
  end

  defp validate_request_subscriptions(_), do: {:error, :subscription_not_found}

  defp resolve_seed(%Subscription{} = subscription, opts) do
    case Keyword.get(opts, :seed_sid) do
      nil ->
        {:ok, opts}

      seed_sid ->
        case match_seed(subscription, seed_sid) do
          nil -> {:error, :seed_not_matching}
          %Seed{} = seed -> {:ok, Keyword.put(opts, :seed, seed)}
        end
    end
  end

  defp validate_deployment_request(
         %SowerClient.Orchestration.DeploymentRequest{} = request,
         garden_id
       ) do
    subs = Subscription.get_subscription_sids(request.subscription_sids)

    cond do
      subs == [] ->
        {:error, :subscription_not_found}

      not Enum.all?(subs, &(&1.garden_id == garden_id)) ->
        {:error, :unauthorized}

      true ->
        {:ok, Repo.preload(subs, :garden)}
    end
  end

  defp do_deployment(request_id, subscriptions, opts) do
    seed_deploys =
      Keyword.get_lazy(opts, :seed_deployments, fn ->
        subscriptions
        |> Enum.reduce([], fn sub, acc ->
          case Keyword.get(opts, :seed) || match_seed(sub) do
            nil ->
              acc

            seed ->
              [
                %SowerClient.Orchestration.SeedDeployment{
                  seed: seed,
                  subscription_sid: sub.sid,
                  profile_name: if(sub.seed_type in ["package", "devshell"], do: sub.name),
                  action: Keyword.get(opts, :direct_action)
                }
                | acc
              ]
          end
        end)
      end)

    dispatch_seed_deploys(
      request_id,
      hd(subscriptions).garden_id,
      seed_deploys,
      subscriptions,
      opts
    )
  end

  defp dispatch_seed_deploys(request_id, garden_id, seed_deploys, subscriptions, opts) do
    force? = Keyword.get(opts, :force, false)
    actor_sid = Keyword.get(opts, :actor_sid)
    event_reason = Keyword.get(opts, :event_reason)
    note = Keyword.get(opts, :note)

    seeds = Enum.map(seed_deploys, & &1.seed)
    garden = Repo.get!(Garden, garden_id)

    unsupported? =
      Enum.any?(seeds, &(&1.seed_type in ["package", "devshell"])) and
        not Garden.managed_profiles_supported?(garden)

    cond do
      unsupported? ->
        {:error, :garden_upgrade_required}

      seeds == [] ->
        Logger.warning(
          msg: "No matching seeds found for deployment request",
          request_id: request_id,
          subscription_count: length(subscriptions)
        )

        {:error, :seeds_not_found}

      true ->
        content_hash = compute_destination_hash(seed_deploys)

        Logger.debug(
          msg: "Processing deployment with matched seeds",
          request_id: request_id,
          seed_count: length(seeds),
          content_hash: content_hash
        )

        case find_duplicate_deployment(garden_id, content_hash, force?) do
          {:skip, existing} ->
            existing = Repo.preload(existing, [:seeds])

            Logger.info(
              msg: "Skipping deployment - duplicate found",
              request_id: request_id,
              deployment_sid: existing.sid,
              content_hash: content_hash
            )

            {:ok,
             %SowerClient.Orchestration.Deployment{
               request_id: request_id,
               sid: existing.sid,
               seed_deployments: seed_deploys,
               skipped: true
             }}

          :proceed ->
            Logger.debug(
              msg: "Creating new deployment record",
              request_id: request_id,
              garden_id: garden_id
            )

            case create_deployment(%{
                   garden_id: garden_id,
                   content_hash: content_hash,
                   last_dispatched_at: DateTime.utc_now(),
                   state: :dispatched,
                   direct_action: Keyword.get(opts, :direct_action),
                   direct_override: Keyword.get(opts, :direct_override, false),
                   seed_deployments:
                     Enum.map(seed_deploys, fn sd ->
                       %Orchestration.SeedDeployment{
                         seed_id: sd.seed.id,
                         subscription_sid: sd.subscription_sid,
                         profile_name: sd.profile_name
                       }
                     end),
                   subscriptions: subscriptions
                 }) do
              {:ok, deploy} ->
                if actor_sid && event_reason do
                  DeploymentEvent.record_event(deploy, :created, event_reason, actor_sid, note)
                end

                subscription_ids = Enum.map(subscriptions, & &1.id)
                cancel_stale_for_subscriptions(subscription_ids)

                Logger.info(
                  msg: "Deployment record created successfully",
                  request_id: request_id,
                  deployment_sid: deploy.sid
                )

                {:ok,
                 %SowerClient.Orchestration.Deployment{
                   request_id: request_id,
                   sid: deploy.sid,
                   seed_deployments: seed_deploys,
                   skipped: false
                 }}

              {:error, reason} ->
                Logger.error(
                  msg: "Failed to create deployment record",
                  request_id: request_id,
                  reason: inspect(reason)
                )

                {:error, reason}
            end
        end
    end
  end

  defp compute_content_hash(seeds) do
    seeds
    |> Enum.map(& &1.id)
    |> Enum.sort()
    |> Enum.join(":")
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end

  defp compute_destination_hash(seed_deploys) do
    if Enum.any?(seed_deploys, & &1.profile_name) do
      seed_deploys
      |> Enum.map(&{&1.seed.id, &1.subscription_sid, &1.profile_name, &1.action})
      |> Enum.sort()
      |> :erlang.term_to_binary()
      |> then(&:crypto.hash(:sha256, &1))
      |> Base.encode16(case: :lower)
    else
      compute_content_hash(Enum.map(seed_deploys, & &1.seed))
    end
  end

  defp find_duplicate_deployment(_garden_id, _content_hash, true), do: :proceed

  defp find_duplicate_deployment(garden_id, content_hash, false) do
    query =
      from(d in __MODULE__,
        where:
          d.garden_id == ^garden_id and
            d.content_hash == ^content_hash and
            (d.result == :success or d.state in [:created, :dispatched, :acknowledged]),
        order_by: [desc: d.inserted_at],
        limit: 1
      )

    case Repo.one(query) do
      nil -> :proceed
      deployment -> {:skip, deployment}
    end
  end

  defp deployment_event_payload(%__MODULE__{} = deployment, request_id) do
    %SowerClient.Orchestration.Deployment{
      request_id: request_id,
      sid: deployment.sid,
      seed_deployments: build_seed_deployments(deployment),
      skipped: false
    }
  end

  defp build_seed_deployments(%__MODULE__{} = deployment) do
    deployment = Repo.preload(deployment, [:subscriptions, seed_deployments: [seed: :tags]])

    Enum.map(deployment.seed_deployments, fn row ->
      subscription_sid =
        row.subscription_sid ||
          if is_nil(row.profile_name) do
            subscription =
              Enum.find(deployment.subscriptions, fn sub ->
                sub.seed_name == row.seed.name and sub.seed_type == row.seed.seed_type
              end)

            get_in(subscription.sid)
          end

      %SowerClient.Orchestration.SeedDeployment{
        seed: row.seed,
        subscription_sid: subscription_sid,
        profile_name: row.profile_name,
        action: deployment.direct_action,
        override: deployment.direct_override
      }
    end)
  end

  defp mark_deployments_dispatched([], _dispatched_at), do: :ok

  defp mark_deployments_dispatched(deployments, dispatched_at) do
    ids = Enum.map(deployments, & &1.id)
    now = DateTime.utc_now()

    from(d in __MODULE__,
      where: d.id in ^ids and d.state in [:created, :dispatched, :acknowledged]
    )
    |> Repo.update_all(
      set: [last_dispatched_at: dispatched_at, state: :dispatched, updated_at: now]
    )

    :ok
  end

  defp finalize_stale_deployment(%__MODULE__{} = deployment, now) do
    previous_org_id = Repo.get_org_id()
    Repo.put_org_id(deployment.org_id)

    result =
      case Repo.get(__MODULE__, deployment.id) do
        nil ->
          :ignore

        %__MODULE__{state: state} = unresolved
        when state in [:created, :dispatched, :acknowledged] ->
          result =
            update_deployment(unresolved, %{deployed_at: now, result: :failure, state: :stale})

          case result do
            {:ok, _} -> DeploymentEvent.record_event(unresolved, :canceled, :stale, "system")
            _ -> :ok
          end

          result

        %__MODULE__{} ->
          :ignore
      end

    Repo.put_org_id(previous_org_id)

    result
  end

  defp stale_after_seconds do
    config = Application.get_env(:sower, Sower.Orchestration, [])
    Keyword.get(config, :stale_after_seconds, @default_stale_after_seconds)
  end

  defp stale_batch_size do
    config = Application.get_env(:sower, Sower.Orchestration, [])
    Keyword.get(config, :stale_batch_size, @default_stale_batch_size)
  end
end
