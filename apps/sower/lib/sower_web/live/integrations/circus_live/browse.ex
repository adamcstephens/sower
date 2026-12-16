defmodule SowerWeb.Integrations.CircusLive.Browse do
  @moduledoc """
  Browses Circus with an organization-scoped connection. A build output can be
  registered as a package seed only after reviewing and confirming its preview.
  """

  use SowerWeb, :live_view

  alias Sower.Integrations
  alias Sower.Integrations.BuildSources.Circus, as: Provider
  alias Sower.Integrations.BuildSources.Circus.Browser
  alias Sower.Integrations.BuildSources.Circus.Import, as: SeedImport
  alias Sower.Orchestration.Seed
  alias Sower.Repo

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
          project: project_hint(params["project"]),
          import_request: nil,
          preview: nil,
          import_error: nil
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

  @impl Phoenix.LiveView
  def handle_event("preview_import", params, socket) do
    %{browser: browser, project: project, connection: connection} = socket.assigns
    output = params["output"]

    with %{import_request: nil, preview: nil, live_action: :build} <- socket.assigns,
         %Browser{build: %Circus.Build{} = build} <- browser.result,
         {^output, _} <- List.keyfind(SeedImport.outputs(build), output, 0) do
      id = build.id
      start_import(socket, fn -> SeedImport.preview(connection, id, project, output) end)
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event("confirm_import", params, socket) do
    token = params["review"]

    case socket.assigns do
      %{import_request: nil, preview: {^token, preview}, connection: connection} ->
        name = if preview.existing, do: preview.name, else: params["name"]
        start_import(socket, fn -> SeedImport.confirm(connection, preview, name) end)

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("cancel_import", _params, socket) do
    if socket.assigns.import_request do
      {:noreply, socket}
    else
      {:noreply, assign(socket, preview: nil, import_error: nil)}
    end
  end

  defp start_import(%Phoenix.LiveView.Socket{} = socket, fun) do
    org_id = socket.assigns.current_user.org_id
    request = Ecto.UUID.generate()

    {:noreply,
     socket
     |> assign(import_request: request, import_error: nil)
     |> start_async(request, fn ->
       Repo.put_org_id(org_id)
       fun.()
     end)}
  end

  @impl Phoenix.LiveView
  def handle_async(request, result, %{assigns: %{import_request: request}} = socket) do
    socket = assign(socket, :import_request, nil)

    case result do
      {:ok, {:ok, %SeedImport{} = preview}} ->
        {:noreply, assign(socket, :preview, {request, preview})}

      {:ok, {:ok, %Seed{} = seed}} ->
        {:noreply,
         socket
         |> put_flash(:info, "Package seed imported from Circus.")
         |> push_navigate(to: ~p"/seeds/#{seed.sid}")}

      {:ok, {:error, :invalid_name}} ->
        {:noreply,
         assign(socket, :import_error, "Seed name must be 1–255 characters and not blank.")}

      {:ok, {:error, reason}} ->
        {:noreply, assign(socket, preview: nil, import_error: import_message(reason))}

      {:exit, _} ->
        {:noreply, assign(socket, preview: nil, import_error: import_message(:unavailable))}
    end
  end

  def handle_async(_stale_request, _result, socket), do: {:noreply, socket}

  defp import_message(:conflict), do: "This store path is unavailable for registration."
  defp import_message(:save_failed), do: "Could not register this package seed. Try again."
  defp import_message(:ineligible), do: "This output is no longer eligible for import."
  defp import_message(:changed), do: "The import details changed. Review the output again."

  defp import_message(:unavailable),
    do: "Could not verify the Circus build. Check the connection and try again."

  defp client(%Phoenix.LiveView.Socket{} = socket, %Integrations.Connection{} = connection) do
    if connected?(socket), do: Provider.client(connection), else: {:ok, nil}
  end

  defp project_hint(id) do
    case Browser.uuid(id) do
      {:ok, project} -> project
      {:error, :not_found} -> nil
    end
  end

  defp query(nil), do: []
  defp query(project), do: [project: project]

  defp page_path(path, project, offset) do
    path <> "?" <> URI.encode_query([offset: offset] ++ query(project))
  end

  defp outputs(assigns) do
    ~H"""
    <div class="mt-10 text-sm [&_table]:mt-4 [&_table]:w-full">
      <h2 class="text-base font-semibold">Named outputs</h2>
      <p
        :if={@loading}
        id="seed-loading"
        tabindex="-1"
        phx-mounted={JS.focus()}
        role="status"
        class="mt-2 text-content-muted"
      >
        Preparing seed preview…
      </p>
      <p
        :if={@error}
        id="seed-error"
        tabindex="-1"
        phx-mounted={JS.focus()}
        role="alert"
        class="mt-2 text-danger"
      >
        {@error}
      </p>
      <%= if @build.outputs && map_size(@build.outputs) > 0 do %>
        <.table id="outputs" rows={Enum.sort(@build.outputs)}>
          <:col :let={{name, _}} label="Name">
            <span class="[overflow-wrap:anywhere]">{name}</span>
          </:col>
          <:col :let={{name, path}} label="Store path">
            <div class="flex flex-wrap items-center gap-3">
              <code class="min-w-0 flex-auto break-all">{path}</code>
              <.button
                :if={{name, path} in @eligible}
                variant={:secondary}
                phx-click="preview_import"
                phx-value-output={name}
                disabled={@loading}
              >
                Import as seed<span class="sr-only">: {name}</span>
              </.button>
            </div>
          </:col>
        </.table>
      <% else %>
        <p class="mt-2 text-content-muted">No named outputs reported.</p>
        <div :if={@eligible != []} class="mt-3 flex flex-wrap items-center gap-3">
          <span>Unnamed output · Build output path</span>
          <.button variant={:secondary} phx-click="preview_import" disabled={@loading}>
            Import as seed
          </.button>
        </div>
      <% end %>
    </div>
    """
  end

  defp seed_preview(assigns) do
    ~H"""
    <form
      id="seed-import"
      phx-submit="confirm_import"
      class="mt-10 space-y-4 rounded-lg border border-line p-4 text-sm [overflow-wrap:anywhere]"
    >
      <input type="hidden" name="review" value={@token} />
      <h2
        id="seed-preview-title"
        tabindex="-1"
        phx-mounted={JS.focus()}
        class="text-base font-semibold"
      >
        Import package seed
      </h2>
      <div>
        <p class="font-medium">
          {if @preview.output, do: "Output: #{@preview.output}", else: "Unnamed output"}
        </p>
        <code class="break-all">{@preview.artifact}</code>
      </div>
      <%= if @preview.existing do %>
        <p>
          Already registered as <strong>{@preview.name}</strong>. Importing again keeps this name
          and all existing tags, merges the tags below and refreshes the seed’s update time.
        </p>
      <% else %>
        <.input
          id="seed-name"
          name="name"
          aria-invalid={@error != nil}
          aria-describedby={@error && "seed-name-error"}
          label="Seed name"
          value={@preview.name}
          required
          maxlength="255"
          disabled={@saving}
        />
      <% end %>
      <p
        :if={@error}
        id="seed-name-error"
        phx-mounted={JS.focus(to: "#seed-name")}
        role="alert"
        class="text-danger"
      >
        {@error}
      </p>
      <div>
        <h3 class="font-medium">Provenance tags</h3>
        <dl class="mt-2 divide-y divide-hairline">
          <div :for={tag <- @preview.tags} class="grid gap-x-3 py-1 sm:grid-cols-[10rem_1fr]">
            <dt class="text-content-muted">{tag.key}</dt>
            <dd class="font-mono">{tag.value}</dd>
          </div>
        </dl>
      </div>
      <p>Matching realtime subscriptions may deploy this seed on confirmation.</p>
      <div class="flex flex-wrap gap-3">
        <.button type="submit" disabled={@saving}>{if @saving,
          do: "Importing…",
          else: "Confirm import"}</.button>
        <.button type="button" variant={:secondary} phx-click="cancel_import" disabled={@saving}>
          Cancel
        </.button>
      </div>
    </form>
    """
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
