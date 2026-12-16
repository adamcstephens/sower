defmodule Sower.Integrations.BuildSources.Circus.Browser do
  @moduledoc """
  Loads one level of the Circus browser from an authenticated client. List pages
  include their parent; build details include the evaluation and published products.
  Remote IDs must be UUIDs before they can enter Circus request paths.
  """

  use TypedStruct

  typedstruct do
    field :page, Circus.Page.t()
    field :project, Circus.Project.t()
    field :jobset, Circus.Jobset.t()
    field :evaluation, Circus.Evaluation.t()
    field :build, Circus.Build.t()
    field :products, [Circus.BuildProduct.t()]
  end

  def load(%Req.Request{} = client, action, params) do
    case params["offset"] || "0" do
      offset when is_binary(offset) and byte_size(offset) <= 10 ->
        case Integer.parse(offset) do
          {n, ""} when n >= 0 -> fetch(client, action, params, limit: 25, offset: n)
          _ -> {:error, :invalid_offset}
        end

      _ ->
        {:error, :invalid_offset}
    end
  end

  defp fetch(%Req.Request{} = client, :projects, _params, opts) do
    case Circus.list_projects(client, opts) do
      {:ok, page} -> {:ok, %__MODULE__{page: page}}
      {:error, _} = error -> error
    end
  end

  defp fetch(%Req.Request{} = client, :jobsets, params, opts) do
    with {:ok, id} <- uuid(params["project_id"]),
         {:ok, project} <- Circus.get_project(client, id),
         {:ok, page} <- Circus.list_jobsets(client, id, opts) do
      {:ok, %__MODULE__{project: project, page: page}}
    else
      {:error, _} = error -> error
    end
  end

  defp fetch(%Req.Request{} = client, :evaluations, params, opts) do
    with {:ok, project_id} <- uuid(params["project_id"]),
         {:ok, id} <- uuid(params["jobset_id"]),
         {:ok, jobset} <- Circus.get_jobset(client, project_id, id),
         true <- jobset.project_id == project_id and jobset.id == id,
         {:ok, page} <- Circus.list_evaluations(client, [jobset_id: id] ++ opts) do
      {:ok, %__MODULE__{jobset: jobset, page: page}}
    else
      false -> {:error, :not_found}
      {:error, _} = error -> error
    end
  end

  defp fetch(%Req.Request{} = client, :builds, params, opts) do
    with {:ok, id} <- uuid(params["evaluation_id"]),
         {:ok, evaluation} <- Circus.get_evaluation(client, id),
         {:ok, page} <- Circus.list_builds(client, [evaluation_id: id] ++ opts) do
      {:ok, %__MODULE__{evaluation: evaluation, page: page}}
    else
      {:error, _} = error -> error
    end
  end

  defp fetch(%Req.Request{} = client, :build, params, _opts) do
    with {:ok, detail} <- build_detail(client, params["build_id"]),
         {:ok, products} <- Circus.list_build_products(client, detail.build.id) do
      {:ok, %{detail | products: products}}
    else
      {:error, _} = error -> error
    end
  end

  def build_detail(%Req.Request{} = client, build_id) do
    with {:ok, id} <- uuid(build_id),
         {:ok, build} <- Circus.get_build(client, id),
         true <- build.id == id,
         {:ok, evaluation_id} <- uuid(build.evaluation_id),
         {:ok, evaluation} <- Circus.get_evaluation(client, evaluation_id),
         true <- evaluation.id == evaluation_id do
      {:ok, %__MODULE__{build: build, evaluation: evaluation}}
    else
      false -> {:error, :not_found}
      {:error, _} = error -> error
    end
  end

  def uuid(id) when byte_size(id) == 36 do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} -> {:ok, uuid}
      :error -> {:error, :not_found}
    end
  end

  def uuid(_), do: {:error, :not_found}
end
