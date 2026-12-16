defmodule Circus do
  @moduledoc """
  Stateless, read-only client for the Circus HTTP API.

  Pass `new/1` a `:base_url` (including any reverse proxy prefix, without
  `/api/v1`) and an `:api_key`. Requests never retry or follow redirects.
  Reads return `{:ok, value}` or `{:error, %Circus.Error{}}`. Paginated reads
  accept `:limit` and `:offset` and return one `Circus.Page` at a time.
  IDs, timestamps and statuses retain their API string representations.
  """

  use TypedStruct

  typedstruct module: Project do
    @moduledoc "A Circus project, its source repository and binary cache settings."

    field :id, String.t(), enforce: true
    field :name, String.t(), enforce: true
    field :repository_url, String.t(), enforce: true
    field :cache_enabled, boolean(), enforce: true
    field :cache_url, String.t()
  end

  typedstruct module: Jobset do
    @moduledoc "A project's evaluation configuration, including source selectors and systems."

    field :id, String.t(), enforce: true
    field :project_id, String.t(), enforce: true
    field :name, String.t(), enforce: true
    field :nix_expression, String.t(), enforce: true
    field :enabled, boolean(), enforce: true
    field :flake_mode, boolean(), enforce: true
    field :only_build_latest, boolean(), enforce: true
    field :trigger_mode, String.t(), enforce: true
    field :branch, String.t()
    field :branch_pattern, String.t()
    field :tag_pattern, String.t()
    field :systems, [String.t()]
  end

  typedstruct module: Evaluation do
    @moduledoc """
    A jobset evaluation at a particular source revision. Circus also uses
    `pr_action` for tag pushes, encoding the tag as `tag:NAME`.
    """

    field :id, String.t(), enforce: true
    field :jobset_id, String.t(), enforce: true
    field :commit_hash, String.t(), enforce: true
    field :evaluation_time, String.t(), enforce: true
    field :status, String.t(), enforce: true
    field :trigger_kind, String.t(), enforce: true
    field :hidden, boolean(), enforce: true
    field :inputs_hash, String.t()
    field :source_scope, String.t()
    field :source_base_commit, String.t()
    field :superseded_by, String.t()
    field :pr_number, integer()
    field :pr_head_branch, String.t()
    field :pr_base_branch, String.t()
    field :pr_action, String.t()
    field :started_at, String.t()
    field :finished_at, String.t()
    field :error_message, String.t()
  end

  typedstruct module: Build do
    @moduledoc """
    One build attempt for an evaluated job. `outputs` maps output names to
    store paths, or is nil if unavailable. `build_output_path` is a separate
    API field and does not imply an output named `out`.
    """

    field :id, String.t(), enforce: true
    field :evaluation_id, String.t(), enforce: true
    field :job_name, String.t(), enforce: true
    field :drv_path, String.t(), enforce: true
    field :status, String.t(), enforce: true
    field :attempt, integer(), enforce: true
    field :created_at, String.t(), enforce: true
    field :is_aggregate, boolean(), enforce: true
    field :signed, boolean(), enforce: true
    field :system, String.t()
    field :started_at, String.t()
    field :completed_at, String.t()
    field :build_output_path, String.t()
    field :outputs, %{optional(String.t()) => String.t()}
    field :error_message, String.t()
  end

  typedstruct module: BuildProduct do
    @moduledoc "A file or directory published by a build, distinct from a named Nix output."

    field :id, String.t(), enforce: true
    field :build_id, String.t(), enforce: true
    field :name, String.t(), enforce: true
    field :path, String.t(), enforce: true
    field :is_directory, boolean(), enforce: true
    field :created_at, String.t(), enforce: true
    field :sha256_hash, String.t()
    field :file_size, integer()
    field :content_type, String.t()
    field :gc_root_path, String.t()
  end

  typedstruct module: Page, enforce: true do
    @moduledoc "One page of resources with the server's total count and effective pagination."

    field :items, [Project.t() | Jobset.t() | Evaluation.t() | Build.t()]
    field :total, non_neg_integer()
    field :limit, pos_integer()
    field :offset, non_neg_integer()
  end

  typedstruct module: Error do
    @moduledoc """
    Failure of a request or decoding its successful response. Transport
    failures have a reason instead of an HTTP status. Bodies are not retained.
    """

    field :kind, :http | :transport | :decode, enforce: true
    field :status, integer()
    field :reason, term()
  end

  def new(opts) do
    key = Keyword.fetch!(opts, :api_key)

    Req.new(
      base_url: Keyword.fetch!(opts, :base_url),
      auth: fn -> {:bearer, key} end,
      retry: false,
      redirect: false,
      decode_body: false
    )
  end

  def list_projects(%Req.Request{} = client, opts \\ []) do
    get(client, "/projects", {:page, Project}, params: opts)
  end

  def get_project(%Req.Request{} = client, id) do
    get(client, "/projects/:id", Project, path_params: [id: id])
  end

  def list_jobsets(%Req.Request{} = client, project_id, opts \\ []) do
    get(client, "/projects/:project_id/jobsets", {:page, Jobset},
      path_params: [project_id: project_id],
      params: opts
    )
  end

  @doc """
  Fetches a jobset by ID. Circus does not check the project ID in this route;
  compare the returned `project_id` when project membership matters.
  """
  def get_jobset(%Req.Request{} = client, project_id, id) do
    get(client, "/projects/:project_id/jobsets/:id", Jobset,
      path_params: [project_id: project_id, id: id]
    )
  end

  @doc "Lists evaluations, optionally filtered by `:jobset_id` and `:status`."
  def list_evaluations(%Req.Request{} = client, opts \\ []) do
    get(client, "/evaluations", {:page, Evaluation}, params: opts)
  end

  def get_evaluation(%Req.Request{} = client, id) do
    get(client, "/evaluations/:id", Evaluation, path_params: [id: id])
  end

  @doc """
  Lists builds by `:evaluation_id`, `:status`, `:system` and `:job_name`.
  Circus treats `:job_name` as a case-insensitive substring pattern, not an
  exact match. Compare the returned job names when exact identity matters.
  """
  def list_builds(%Req.Request{} = client, opts \\ []) do
    get(client, "/builds", {:page, Build}, params: opts)
  end

  def get_build(%Req.Request{} = client, id) do
    get(client, "/builds/:id", Build, path_params: [id: id])
  end

  def list_build_products(%Req.Request{} = client, build_id) do
    get(client, "/builds/:id/products", {:list, BuildProduct}, path_params: [id: build_id])
  end

  defp get(%Req.Request{} = client, path, shape, opts) do
    case Req.get(client, [url: "/api/v1" <> path] ++ opts) do
      {:ok, %Req.Response{status: status} = response} when status in 200..299 ->
        with {:ok, body} <- Jason.decode(response.body),
             {:ok, value} <- decode(shape, body) do
          {:ok, value}
        else
          _ -> {:error, %Error{kind: :decode, status: status}}
        end

      {:ok, %Req.Response{} = response} ->
        {:error, %Error{kind: :http, status: response.status}}

      {:error, reason} ->
        {:error, %Error{kind: :transport, reason: reason}}
    end
  end

  defp decode({:page, resource}, %{
         "items" => items,
         "total" => total,
         "limit" => limit,
         "offset" => offset
       })
       when is_integer(total) and total >= 0 and is_integer(limit) and limit > 0 and
              is_integer(offset) and offset >= 0 do
    case decode({:list, resource}, items) do
      {:ok, rows} -> {:ok, %Page{items: rows, total: total, limit: limit, offset: offset}}
      :error -> :error
    end
  end

  defp decode({:list, resource}, items) when is_list(items) do
    items
    |> Enum.reduce_while([], fn item, acc ->
      case decode(resource, item) do
        {:ok, row} -> {:cont, [row | acc]}
        :error -> {:halt, :error}
      end
    end)
    |> case do
      :error -> :error
      rows -> {:ok, Enum.reverse(rows)}
    end
  end

  defp decode(resource, body) when is_atom(resource) and is_map(body) do
    Enum.reduce_while(resource.__info__(:struct), {:ok, struct(resource)}, fn field, {:ok, row} ->
      name = field.field
      value = body[Atom.to_string(name)]

      cond do
        is_nil(value) and not field.required -> {:cont, {:ok, row}}
        valid?(name, value) -> {:cont, {:ok, Map.replace!(row, name, value)}}
        true -> {:halt, :error}
      end
    end)
  end

  defp decode(_, _), do: :error

  defp valid?(name, value) when name in [:attempt, :file_size, :pr_number], do: is_integer(value)

  defp valid?(name, value)
       when name in [
              :cache_enabled,
              :enabled,
              :flake_mode,
              :only_build_latest,
              :hidden,
              :is_aggregate,
              :signed,
              :is_directory
            ],
       do: is_boolean(value)

  defp valid?(:systems, value), do: is_list(value) and Enum.all?(value, &is_binary/1)

  defp valid?(:outputs, value) do
    is_map(value) and Enum.all?(value, fn {_name, path} -> is_binary(path) end)
  end

  defp valid?(_, value), do: is_binary(value)
end
