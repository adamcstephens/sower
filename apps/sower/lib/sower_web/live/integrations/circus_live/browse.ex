defmodule SowerWeb.Integrations.CircusLive.Browse do
  @moduledoc """
  Read-only Circus navigation. Resolve the organization-scoped connection and
  credentials in the LiveView, then run only remote reads in the async task.
  """

  use SowerWeb, :live_view

  alias Sower.Integrations
  alias Sower.Integrations.BuildSources.Circus, as: Provider
  alias Sower.Integrations.BuildSources.Circus.Browser

  @impl Phoenix.LiveView
  def handle_params(%{"sid" => sid} = params, uri, socket) do
    action = socket.assigns.live_action

    with %Integrations.Connection{} = connection <- Integrations.get_connection_sid(sid),
         {:ok, client} <- client(socket, connection) do
      socket =
        socket
        |> assign(
          connection: connection,
          page_title: String.capitalize(to_string(action)),
          path: URI.parse(uri).path,
          project: project_hint(params["project"])
        )
        |> assign_async(
          :browser,
          fn ->
            case Browser.load(client, action, params) do
              {:ok, browser} -> {:ok, %{browser: browser}}
              {:error, reason} -> {:error, reason}
            end
          end,
          reset: true
        )

      {:noreply, socket}
    else
      _ ->
        {:noreply,
         socket |> put_flash(:error, "Connection not found") |> redirect(to: ~p"/integrations")}
    end
  end

  defp client(%Phoenix.LiveView.Socket{} = socket, %Integrations.Connection{} = connection) do
    if connected?(socket), do: Provider.client(connection), else: {:ok, nil}
  end

  defp project_hint(id) when byte_size(id) == 36 do
    case Ecto.UUID.cast(id) do
      {:ok, project} -> project
      :error -> nil
    end
  end

  defp project_hint(_), do: nil

  defp query(nil), do: []
  defp query(project), do: [project: project]

  defp page_path(path, project, offset) do
    path <> "?" <> URI.encode_query([offset: offset] ++ query(project))
  end

  defp provenance(assigns) do
    ~H"""
    <div class="mt-6 text-sm leading-6">
      <p>Evaluation <code class="break-all">{@evaluation.id}</code> · {@evaluation.status}</p>
      <p class="text-content-muted">
        {source_label(@evaluation)} · <code class="break-all">{@evaluation.commit_hash}</code>
      </p>
      <p class="text-content-muted">
        Jobset <code class="break-all">{@evaluation.jobset_id}</code> · {@evaluation.evaluation_time}
      </p>
    </div>
    """
  end

  defp source_label(%Circus.Evaluation{} = evaluation) do
    [source_ref(evaluation), evaluation.trigger_kind]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" · ")
  end

  defp source_ref(%Circus.Evaluation{pr_action: "tag:" <> tag}), do: "Tag " <> tag

  defp source_ref(%Circus.Evaluation{pr_number: number} = evaluation) when not is_nil(number) do
    "PR ##{number} #{evaluation.pr_head_branch}"
  end

  defp source_ref(%Circus.Evaluation{} = evaluation) do
    evaluation.pr_head_branch || evaluation.source_scope
  end

  defp message({:error, :not_found}), do: "Circus resource not found."
  defp message({:error, :invalid_offset}), do: "Invalid page offset."
  defp message({:error, %Circus.Error{status: 404}}), do: "Circus resource not found."

  defp message({:error, %Circus.Error{status: status}}) when status in [401, 403],
    do: "Circus denied access. Check the connection’s API key and permissions."

  defp message({:error, %Circus.Error{kind: :decode}}),
    do: "Circus returned an unexpected response."

  defp message(_), do: "Could not load data from Circus. Check the connection and try again."
end
