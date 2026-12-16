defmodule Sower.Integrations.BuildSources.Circus.Import do
  @moduledoc """
  Previews and explicitly registers one Circus package output for the current
  organization. Keep the preview server-side. Confirmation rechecks the remote
  provenance and preserves an existing seed's name and tags.

  Circus does not snapshot project URLs or jobset expressions at evaluation
  time. Never derive historical repo or attr tags from those mutable settings.
  """
  use TypedStruct

  import Ecto.Query, only: [lock: 2]

  alias Sower.Integrations.BuildSources.Circus, as: Provider
  alias Sower.Integrations.BuildSources.Circus.Browser
  alias Sower.Integrations.Connection
  alias Sower.Orchestration.Seed
  alias Sower.Repo
  alias SowerClient.SeedTag

  typedstruct enforce: true do
    field :artifact, String.t()
    field :output, String.t() | nil
    field :name, String.t()
    field :tags, [SeedTag.t()]
    field :existing, Seed.t() | nil
    field :build_id, String.t()
    field :project_id, String.t() | nil
    field :base_url, String.t()
  end

  def outputs(%Circus.Build{status: "succeeded", is_aggregate: false} = build) do
    if map_size(build.outputs || %{}) == 0 do
      for path <- [build.build_output_path], package?(path), do: {nil, path}
    else
      for {name, path} <- build.outputs, String.trim(name) != "", package?(path) do
        {name, path}
      end
      |> Enum.sort()
    end
  end

  def outputs(%Circus.Build{}), do: []

  defp package?(path) do
    Nix.store_path?(path) and byte_size(path) <= 255 and not Nix.store_derivation?(path)
  end

  def preview(%Connection{} = connection, build_id, project_id, output) do
    with {:ok, client} <- Provider.client(connection),
         {:ok, detail} <- Browser.build_detail(client, build_id),
         {^output, artifact} <- List.keyfind(outputs(detail.build), output, 0),
         {:ok, jobset_id} <- Browser.uuid(detail.evaluation.jobset_id),
         {:ok, verified_id} <- verify_project(client, project_id, jobset_id) do
      tags = tags(connection, detail, output, verified_id)
      existing = Repo.get_by(Seed, artifact: artifact)

      cond do
        existing && existing.seed_type != "package" ->
          {:error, :conflict}

        # PostgreSQL text excludes NUL; leave room in the composite seed-tag B-tree key.
        Enum.any?(tags, &(byte_size(&1.value) > 2048 or String.contains?(&1.value, <<0>>))) ->
          {:error, :ineligible}

        true ->
          {:ok,
           %__MODULE__{
             artifact: artifact,
             output: output,
             name: get_in(existing.name) || suggested_name(detail.build),
             tags: tags,
             existing: existing,
             build_id: detail.build.id,
             project_id: verified_id,
             base_url: connection.base_url
           }}
      end
    else
      nil -> {:error, :ineligible}
      {:error, _} -> {:error, :unavailable}
    end
  end

  def confirm(%Connection{} = connection, %__MODULE__{} = proposed, name) do
    name = get_in(proposed.existing.name) || name

    with :ok <- validate_name(name),
         {:ok, current} <-
           preview(connection, proposed.build_id, proposed.project_id, proposed.output),
         true <- current == proposed do
      Repo.transact(fn ->
        case Repo.one(lock(Connection.current(connection), "FOR SHARE")) do
          nil -> {:error, :unavailable}
          %Connection{} -> register(current, name)
        end
      end)
    else
      false -> {:error, :changed}
      {:error, _} = error -> error
    end
  end

  defp validate_name(name) do
    if is_binary(name) and Regex.match?(~r/\A[^\x00]{1,255}\z/u, name) and String.trim(name) != "" do
      :ok
    else
      {:error, :invalid_name}
    end
  end

  defp register(%__MODULE__{} = current, name) do
    attrs = %{
      name: name,
      seed_type: "package",
      artifact: current.artifact,
      tags: Enum.map(current.tags, &Map.from_struct/1)
    }

    case Seed.create(attrs) do
      {:ok, %Seed{name: ^name}} = result ->
        result

      {:ok, _} ->
        {:error, :changed}

      {:error, %Ecto.Changeset{errors: errors}} ->
        if Keyword.has_key?(errors, :artifact),
          do: {:error, :conflict},
          else: {:error, :save_failed}
    end
  end

  defp verify_project(%Req.Request{}, nil, _jobset_id), do: {:ok, nil}

  defp verify_project(%Req.Request{} = client, project_id, jobset_id) do
    with {:ok, id} <- Browser.uuid(project_id),
         {:ok, jobset} <- Circus.get_jobset(client, id, jobset_id),
         true <- jobset.id == jobset_id and jobset.project_id == id do
      {:ok, id}
    else
      _ -> {:error, :unavailable}
    end
  end

  defp suggested_name(%Circus.Build{system: system} = build) when system not in [nil, ""] do
    String.replace_prefix(build.job_name, system <> ".", "")
  end

  defp suggested_name(%Circus.Build{} = build), do: build.job_name

  defp tags(%Connection{} = connection, %Browser{} = detail, output, project_id) do
    build = detail.build
    evaluation = detail.evaluation

    metadata =
      [
        git_rev: evaluation.commit_hash,
        system: build.system,
        circus_connection: connection.sid,
        circus_project: project_id,
        circus_evaluation: evaluation.id,
        circus_build: build.id,
        circus_attempt: Integer.to_string(build.attempt),
        circus_job: build.job_name,
        circus_jobset: evaluation.jobset_id,
        circus_trigger: evaluation.trigger_kind,
        output: output
      ] ++ ref(evaluation)

    for {key, value} <- metadata, value not in [nil, ""] do
      %SeedTag{key: Atom.to_string(key), value: value}
    end
  end

  defp ref(%Circus.Evaluation{
         trigger_kind: "source_change",
         source_scope: "tags",
         pr_action: "tag:" <> tag
       }),
       do: [git_tag: tag]

  defp ref(%Circus.Evaluation{trigger_kind: "source_change", source_scope: "branch:" <> branch})
       when branch != "HEAD", do: [git_branch: branch]

  defp ref(%Circus.Evaluation{}), do: []
end
