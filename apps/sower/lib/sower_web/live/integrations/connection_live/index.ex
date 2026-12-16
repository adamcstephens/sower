defmodule SowerWeb.Integrations.ConnectionLive.Index do
  @moduledoc """
  Manages the current organization's Circus connections. Credentials are accepted on
  save but are never rendered or retained in the form assigns.
  """
  use SowerWeb, :live_view

  alias Sower.Integrations
  alias Sower.Integrations.BuildSources.Circus
  alias Sower.Integrations.Connection
  alias Sower.Repo

  @impl Phoenix.LiveView
  def mount(_params, _session, socket) do
    {:ok, assign(socket, testing_sid: nil)}
  end

  @impl Phoenix.LiveView
  def handle_params(params, _url, socket) do
    socket = assign(socket, :connections, Integrations.list_connections())

    case socket.assigns.live_action do
      :index ->
        {:noreply, assign(socket, page_title: "Integrations", connection: nil, form: nil)}

      :new ->
        {:noreply, open_form(socket, %Connection{}, "Add connection")}

      :edit ->
        case Integrations.get_connection_sid(params["sid"]) do
          %Connection{} = connection ->
            {:noreply, open_form(socket, connection, "Edit connection")}

          nil ->
            {:noreply,
             socket
             |> clear_flash()
             |> put_flash(:error, "Connection not found")
             |> push_navigate(to: ~p"/integrations")}
        end
    end
  end

  @impl Phoenix.LiveView
  def handle_event("save", %{"connection" => attrs}, socket) do
    socket = clear_flash(socket)

    case socket.assigns.live_action do
      :new ->
        save_result(socket, Integrations.create_connection(attrs), :new)

      :edit ->
        save_result(
          socket,
          Integrations.update_connection(socket.assigns.connection, attrs),
          :edit
        )

      :index ->
        {:noreply, socket}
    end
  end

  def handle_event("delete", %{"sid" => sid}, socket) do
    socket = clear_flash(socket)

    case Integrations.get_connection_sid(sid) do
      nil ->
        {:noreply, put_flash(socket, :error, "Connection not found")}

      %Connection{} = connection ->
        case Integrations.delete_connection(connection) do
          {:ok, _connection} ->
            {:noreply,
             socket
             |> assign(:connections, Integrations.list_connections())
             |> put_flash(:info, "Connection deleted")}

          {:error, _changeset} ->
            {:noreply, put_flash(socket, :error, "Could not delete connection")}
        end
    end
  end

  def handle_event("test", %{"sid" => sid}, %{assigns: %{testing_sid: nil}} = socket) do
    socket = clear_flash(socket)

    case Integrations.get_connection_sid(sid) do
      nil ->
        {:noreply, put_flash(socket, :error, "Connection not found")}

      %Connection{} = connection ->
        org_id = connection.org_id

        {:noreply,
         socket
         |> assign(:testing_sid, sid)
         |> start_async(:test_connection, fn ->
           Repo.put_org_id(org_id)

           case Circus.test_connection(connection) do
             :ok -> :ok
             {:error, :not_found} -> :not_found
             {:error, _error} -> :failed
           end
         end)}
    end
  end

  def handle_event("test", _params, socket), do: {:noreply, socket}

  @impl Phoenix.LiveView
  def handle_async(:test_connection, result, socket) do
    socket = socket |> clear_flash() |> assign(:testing_sid, nil)

    case result do
      {:ok, :ok} ->
        {:noreply, put_flash(socket, :info, "Circus connection works")}

      {:ok, :not_found} ->
        {:noreply, put_flash(socket, :error, "Connection not found")}

      _ ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "Could not connect to Circus. Check the base URL and read-only API key."
         )}
    end
  end

  defp open_form(socket, %Connection{} = connection, title) do
    assign(socket,
      page_title: title,
      connection: connection,
      form: to_form(Integrations.change_connection(connection), as: :connection)
    )
  end

  defp save_result(socket, {:ok, %Connection{} = connection}, :new) do
    {:noreply,
     socket
     |> put_flash(:info, "Connection added")
     |> push_navigate(to: ~p"/integrations/#{connection.sid}")}
  end

  defp save_result(socket, {:ok, %Connection{}}, :edit) do
    {:noreply,
     socket |> put_flash(:info, "Connection updated") |> push_patch(to: ~p"/integrations")}
  end

  defp save_result(socket, {:error, %Ecto.Changeset{} = changeset}, _action) do
    {:noreply, assign(socket, :form, to_form(changeset, as: :connection, action: :validate))}
  end
end
