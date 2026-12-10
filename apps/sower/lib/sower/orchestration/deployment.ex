defmodule Sower.Orchestration.Deployment do
  @moduledoc """
  Persists, plans, and dispatches garden deployments.

  Pending plans select manually permitted subscriptions and use seed membership
  across successful and unresolved deployments, including multi-seed deployments.
  Requests use the existing asynchronous dispatch path; empty selectors select
  only pending work. Profile deployments require a capable garden and a matching
  subscription; direct deployment never targets these seeds.
  NixOS and Home Manager subscription plans retain their trigger and exact
  subscription SID for replay, without changing seed-only deduplication.
  """

  use Sower.Schema
  use Flop.Schema
  import Ecto.Changeset
  import Ecto.Query, warn: false

  alias Sower.Repo
  alias Sower.Accounts.User
  alias Sower.Orchestration
  alias Sower.Orchestration.{DeploymentEvent, DeploymentPubSub, Garden, Seed, Subscription}
  alias SowerClient.Orchestration.Subscription.Policy

  require Logger
  require SowerClient.Seed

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
    |> put_seed_associations(attrs)
    |> put_assoc(:subscriptions, Map.get(attrs, :subscriptions, deployment.subscriptions))
    |> validate_number(:retry_ordinal, greater_than: 0)
    |> validate_required([])
  end

  defp put_seed_associations(changeset, %{seed_deployments: rows}) do
    put_assoc(changeset, :seed_deployments, rows)
  end

  defp put_seed_associations(changeset, attrs) do
    put_assoc(changeset, :seeds, Map.get(attrs, :seeds, changeset.data.seeds))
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
    |> Repo.preload([:subscriptions, :seed_deployments, seeds: [:tags]])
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
        |> Repo.preload([:garden, :subscriptions, :seed_deployments, seeds: [:tags]])

      cond do
        is_nil(deployment) ->
          Repo.rollback(:deployment_not_found)

        user.org_id != deployment.org_id ->
          Repo.rollback(:unauthorized)

        deployment.result not in [:success, :failure] ->
          Repo.rollback(:deployment_not_retryable)

        not supports_targets?(deployment.garden, deployment.seeds) ->
          Repo.rollback(:garden_upgrade_required)

        not profile_subscriptions_match?(deployment) ->
          Repo.rollback(:seed_not_matching)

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
                Enum.map(
                  deployment.seed_deployments,
                  &Map.take(&1, [
                    :seed_id,
                    :subscription_sid,
                    :subscription_action,
                    :subscription_trigger
                  ])
                ),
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
                  Repo.preload(retry_deployment, [
                    :garden,
                    :subscriptions,
                    :seed_deployments,
                    seeds: [:tags]
                  ])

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
    overdue =
      available_subscriptions(Subscription.catch_up_overdue_schedules(garden, now: now), garden)

    overdue_sub_ids = MapSet.new(overdue, & &1.id)

    unresolved =
      garden
      |> list_unresolved_deployments_for_garden()
      |> Enum.filter(&supports_targets?(garden, &1.seeds))
      |> Enum.filter(&profile_subscriptions_match?/1)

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
    |> Enum.map(fn {_subscription, item} -> item.seed end)
    |> Enum.uniq_by(& &1.id)
  end

  defp pending_plan(%Garden{} = garden) do
    now = DateTime.utc_now()

    deployed =
      from(d in __MODULE__,
        join: sd in assoc(d, :seed_deployments),
        where:
          d.garden_id == ^garden.id and
            (sd.result == :success or d.result == :success or
               d.state in [:created, :dispatched, :acknowledged]),
        select: {sd.seed_id, sd.subscription_sid, sd.subscription_action}
      )
      |> Repo.all()
      |> MapSet.new(fn
        {seed_id, _sid, nil} -> {seed_id, nil, nil}
        key -> key
      end)

    from(s in Subscription,
      where: s.garden_id == ^garden.id,
      order_by: [asc: s.inserted_at, asc: s.id]
    )
    |> Repo.all()
    |> available_subscriptions(garden)
    |> Enum.flat_map(fn sub ->
      with {:allow, action} <-
             Policy.evaluate(sub.policy, :manual, now, sub.seed_type, sub.timezone),
           %Seed{} = seed <- match_seed(sub) do
        item = subscription_item(sub, seed, :manual, action)

        {sid, cap} =
          if SowerClient.Seed.profile_type?(seed.seed_type),
            do: {sub.sid, item.action},
            else: {nil, nil}

        if MapSet.member?(deployed, {seed.id, sid, cap}) or
             (cap == "stage" and MapSet.member?(deployed, {seed.id, sid, "activate"})),
           do: [],
           else: [{sub, item}]
      else
        _ -> []
      end
    end)
    |> Enum.uniq_by(fn {_sub, item} -> item.seed.id end)
  end

  # Deployment request handling

  def deploy_subscription(%Subscription{} = sub, opts \\ []) do
    subscription = Repo.preload(sub, :garden)

    case subscription.garden do
      nil ->
        {:error, :garden_not_found}

      %Garden{} = garden ->
        event_reason = Keyword.get(opts, :event_reason)
        trigger = if event_reason, do: Policy.trigger_for_reason(event_reason), else: :manual
        now = DateTime.utc_now()

        case Policy.evaluate(
               subscription.policy,
               trigger,
               now,
               subscription.seed_type,
               subscription.timezone
             ) do
          {:allow, action} ->
            case resolve_seed(subscription, opts) do
              {:ok, opts} ->
                request_id = SowerClient.Sid.generate("req")

                opts =
                  Keyword.merge(opts, subscription_trigger: trigger, subscription_action: action)

                process_deployment(request_id, [subscription], garden, opts)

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
    override? = Keyword.get(opts, :override, false)
    requested_action = Keyword.get(opts, :action)
    action = requested_action || "activate"
    supported_actions = Map.get(Policy.actions_by_seed_type(), seed.seed_type, [])

    cond do
      override? and is_nil(requested_action) ->
        {:error, :override_action_required}

      override? and is_nil(Keyword.get(opts, :reason)) ->
        {:error, :override_reason_required}

      SowerClient.Seed.profile_type?(seed.seed_type) or to_string(action) not in supported_actions ->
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
    if supports_capability?(garden, :direct_override),
      do: {:ok, action, :direct_override},
      else: {:error, :garden_upgrade_required}
  end

  defp supports_capability?(%Garden{} = garden, capability) do
    case SowerWeb.Presence.get_by_key("garden:presence", garden.sid) do
      %{metas: [_ | _] = metas} -> Enum.all?(metas, &(Map.get(&1, capability) == true))
      _ -> false
    end
  end

  defp supports_targets?(%Garden{} = garden, targets) do
    supported = supported_profile_types(garden)
    Enum.all?(targets, &SowerClient.Seed.supported_target?(&1.seed_type, supported))
  end

  defp available_subscriptions(subscriptions, %Garden{} = garden) do
    supported = supported_profile_types(garden)
    Enum.filter(subscriptions, &SowerClient.Seed.supported_target?(&1.seed_type, supported))
  end

  defp supported_profile_types(%Garden{} = garden) do
    case SowerWeb.Presence.get_by_key("garden:presence", garden.sid) do
      %{metas: [_ | _] = metas} ->
        Enum.filter(SowerClient.Seed.subscription_profile_types(), fn type ->
          Enum.all?(metas, &(type in Map.get(&1, :subscription_profile_types, [])))
        end)

      _ ->
        []
    end
  end

  def request_deployment(%SowerClient.Orchestration.DeploymentRequest{} = request) do
    with {:ok, subs} <- validate_request_subscriptions(request.subscription_sids) do
      if supports_targets?(hd(subs).garden, subs),
        do:
          do_deployment(request.request_id, subs,
            force: request.force,
            subscription_trigger: request.subscription_trigger || "manual"
          ),
        else: {:error, :garden_upgrade_required}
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
        {subscriptions, seed_deployments} = Enum.unzip(plan)

        process_deployment(request.request_id, subscriptions, garden,
          seed_deployments: seed_deployments,
          actor_sid: garden.sid,
          event_reason: garden_request_reason(subscriptions, "manual")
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
             subscription_trigger: request.subscription_trigger || "manual",
             actor_sid: garden.sid,
             event_reason:
               garden_request_reason(subscriptions, request.subscription_trigger || "manual")
           ) do
      {:ok, request_id, pid}
    else
      {:error, _} = error -> error
    end
  end

  def process_deployment(request_id, subscriptions, %Garden{} = garden, opts \\ []) do
    if supports_targets?(garden, subscriptions),
      do: start_deployment(request_id, subscriptions, garden, opts),
      else: {:error, :garden_upgrade_required}
  end

  defp start_deployment(request_id, subscriptions, %Garden{} = garden, opts) do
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
            Logger.error(
              msg: "Deployment processing failed",
              request_id: request_id,
              reason: to_string(reason)
            )

            SowerWeb.Endpoint.broadcast(
              "garden:#{garden.sid}",
              "deployment:error",
              %{request_id: request_id, reason: to_string(reason)}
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

  defp garden_request_reason(subscriptions, trigger) do
    if Enum.any?(subscriptions, &SowerClient.Seed.profile_type?(&1.seed_type)) do
      case trigger do
        "manual" -> :user_triggered
        "scheduled" -> :schedule_triggered
        "poll_on_connect" -> :poll_on_connect
      end
    else
      :realtime_triggered
    end
  end

  defp do_deployment(request_id, subscriptions, opts) do
    plan =
      Keyword.get_lazy(opts, :seed_deployments, fn ->
        plan_subscription_items(subscriptions, opts)
      end)

    case plan do
      {:error, _} = error ->
        error

      items ->
        dispatch_seed_deploys(request_id, hd(subscriptions).garden_id, items, subscriptions, opts)
    end
  end

  defp plan_subscription_items(subscriptions, opts) do
    trigger = Keyword.get(opts, :subscription_trigger, :manual)
    now = DateTime.utc_now()

    Enum.reduce_while(subscriptions, [], fn sub, acc ->
      case Keyword.get(opts, :seed) || match_seed(sub) do
        nil ->
          {:cont, acc}

        %Seed{seed_type: type} = seed when SowerClient.Seed.profile_type?(type) ->
          case Policy.evaluate(sub.policy, trigger, now, type, sub.timezone) do
            {:allow, action} ->
              cap = Policy.clamp_action(action, Keyword.get(opts, :subscription_action, action))
              {:cont, [subscription_item(sub, seed, trigger, cap) | acc]}

            {:confirm, _} ->
              {:halt, {:error, :confirmation_required}}

            :deny ->
              {:halt, {:error, :policy_denied}}
          end

        seed ->
          {:cont, [subscription_item(sub, seed, trigger, nil) | acc]}
      end
    end)
  end

  defp subscription_item(%Subscription{} = sub, %Seed{} = seed, trigger, action) do
    item = %SowerClient.Orchestration.SeedDeployment{subscription_sid: sub.sid, seed: seed}

    cond do
      SowerClient.Seed.profile_type?(seed.seed_type) ->
        %{item | action: to_string(action), subscription_trigger: to_string(trigger)}

      seed.seed_type in ["nixos", "home-manager"] ->
        %{item | subscription_trigger: to_string(trigger)}

      true ->
        item
    end
  end

  defp dispatch_seed_deploys(request_id, garden_id, seed_deploys, subscriptions, opts) do
    force? = Keyword.get(opts, :force, false)
    actor_sid = Keyword.get(opts, :actor_sid)
    event_reason = Keyword.get(opts, :event_reason)
    note = Keyword.get(opts, :note)

    seeds = Enum.map(seed_deploys, & &1.seed)

    if seeds == [] do
      Logger.warning(
        msg: "No matching seeds found for deployment request",
        request_id: request_id,
        subscription_count: length(subscriptions)
      )

      {:error, :seeds_not_found}
    else
      content_hash = compute_content_hash(seed_deploys)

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
                 seed_deployments: Enum.map(seed_deploys, &seed_row/1),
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

  defp seed_row(%SowerClient.Orchestration.SeedDeployment{subscription_trigger: nil} = item),
    do: %{seed_id: item.seed.id}

  defp seed_row(%SowerClient.Orchestration.SeedDeployment{} = item) do
    %{
      seed_id: item.seed.id,
      subscription_sid: item.subscription_sid,
      subscription_trigger: item.subscription_trigger,
      subscription_action: item.action
    }
  end

  defp compute_content_hash(items) do
    items
    |> Enum.map(fn item ->
      if SowerClient.Seed.profile_type?(item.seed.seed_type),
        do: "#{item.seed.id}/#{item.subscription_sid}/#{item.action}",
        else: item.seed.id
    end)
    |> Enum.sort()
    |> Enum.join(":")
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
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
    rows = Map.new(deployment.seed_deployments, &{&1.seed_id, &1})

    Enum.map(deployment.seeds, fn seed ->
      row = Map.fetch!(rows, seed.id)

      subscription_sid =
        deployment.subscriptions
        |> Enum.find(fn sub ->
          sub.seed_name == seed.name and sub.seed_type == seed.seed_type
        end)
        |> case do
          nil -> nil
          sub -> sub.sid
        end

      %SowerClient.Orchestration.SeedDeployment{
        seed: seed,
        subscription_sid: row.subscription_sid || subscription_sid,
        subscription_trigger: row.subscription_sid && row.subscription_trigger,
        action: row.subscription_action || deployment.direct_action,
        override: deployment.direct_override
      }
    end)
  end

  defp profile_subscriptions_match?(%__MODULE__{} = deployment) do
    rows = Map.new(deployment.seed_deployments, &{&1.seed_id, &1})

    Enum.all?(deployment.seeds, fn seed ->
      if SowerClient.Seed.profile_type?(seed.seed_type) do
        row = Map.fetch!(rows, seed.id)

        Enum.any?(deployment.subscriptions, fn sub ->
          sub.sid == row.subscription_sid and sub.seed_type == seed.seed_type and
            sub.seed_name == seed.name and
            Enum.all?(sub.rules, fn rule ->
              Enum.any?(seed.tags, &(&1.key == rule.key and &1.value == rule.value))
            end)
        end)
      else
        true
      end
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
