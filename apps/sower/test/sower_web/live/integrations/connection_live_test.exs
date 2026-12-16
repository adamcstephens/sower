defmodule SowerWeb.Integrations.ConnectionLiveTest do
  use SowerWeb.ConnCase

  import Phoenix.LiveViewTest

  alias Sower.Integrations
  alias Sower.Repo

  @attrs %{name: "CI", base_url: "https://circus.example.test", api_key: "test-only-key"}

  setup :register_and_log_in_user

  test "adds a connection and opens its browser", %{conn: conn, user: user} do
    Repo.put_org_id(user.org_id)
    {:ok, view, _html} = live(conn, ~p"/integrations")

    view |> element("a", "Add connection") |> render_click()
    assert_patch(view, ~p"/integrations/new")

    html = submit(view, %{@attrs | name: ""})
    assert html =~ "can&#39;t be blank"
    refute html =~ @attrs.api_key

    view |> form("#connection-form", connection: @attrs) |> render_submit()
    assert [connection] = Integrations.list_connections()
    assert_redirect(view, ~p"/integrations/#{connection.sid}")
  end

  test "edits without pre-filling the key and requires a new key when changing the URL", %{
    conn: conn,
    user: user
  } do
    Repo.put_org_id(user.org_id)
    {:ok, connection} = Integrations.create_connection(@attrs)
    {:ok, view, html} = live(conn, ~p"/integrations/#{connection.sid}/edit")
    refute html =~ @attrs.api_key
    assert has_element?(view, ~s(input[type="password"][value=""]))

    html = submit(view, %{@attrs | base_url: "https://other.example.test", api_key: ""})
    assert has_element?(view, ~s(input[type="password"].border-danger))
    assert html =~ "Edit connection"
    assert Integrations.get_connection_sid(connection.sid).base_url == @attrs.base_url

    submit(view, %{@attrs | name: "Build farm", api_key: ""})
    assert_patch(view, ~p"/integrations")
    assert has_element?(view, "#connections", "Build farm")
  end

  test "lists and removes only current-org connections", %{conn: conn, user: user} do
    foreign = Sower.AccountsFixtures.user_fixture()
    Repo.put_org_id(foreign.org_id)
    {:ok, other_connection} = Integrations.create_connection(%{@attrs | name: "Foreign CI"})
    Repo.put_org_id(user.org_id)
    {:ok, connection} = Integrations.create_connection(@attrs)

    {:ok, view, html} = live(conn, ~p"/integrations")
    refute html =~ other_connection.name

    assert render_click(view, "delete", %{"sid" => other_connection.sid}) =~
             "Connection not found"

    assert render_click(view, "test", %{"sid" => other_connection.sid}) =~ "Connection not found"

    view |> element("#connection-#{connection.sid} button", "Delete") |> render_click()
    refute has_element?(view, "#connection-#{connection.sid}")
    assert Integrations.get_connection_sid(connection.sid) == nil

    assert {:error, {:live_redirect, %{to: "/integrations"}}} =
             live(conn, ~p"/integrations/#{other_connection.sid}/edit")

    Repo.put_org_id(foreign.org_id)
    assert Integrations.get_connection_sid(other_connection.sid)
  end

  test "tests saved credentials without exposing an upstream error body", %{
    conn: conn,
    user: user
  } do
    Repo.put_org_id(user.org_id)

    url =
      Sower.CircusServer.start(fn %Plug.Conn{} = request ->
        assert request.request_path == "/api/v1/projects"

        case Plug.Conn.get_req_header(request, "authorization") do
          ["Bearer " <> key] when key == @attrs.api_key ->
            request
            |> Plug.Conn.put_resp_content_type("application/json")
            |> Plug.Conn.send_resp(200, ~s({"items":[],"total":0,"limit":1,"offset":0}))

          _ ->
            Plug.Conn.send_resp(request, 401, "upstream-secret-detail")
        end
      end)

    {:ok, good} = Integrations.create_connection(%{@attrs | base_url: url})

    {:ok, bad} =
      Integrations.create_connection(%{
        @attrs
        | name: "Wrong key",
          base_url: url,
          api_key: "wrong"
      })

    {:ok, view, _html} = live(conn, ~p"/integrations")
    view |> element("#connection-#{good.sid} button", "Test") |> render_click()
    assert render_async(view, 5_000) =~ "Circus connection works"

    view |> element("#connection-#{bad.sid} button", "Test") |> render_click()
    html = render_async(view, 5_000)
    assert html =~ "Could not connect to Circus"
    refute html =~ "upstream-secret-detail"
  end

  defp submit(view, attrs) do
    view |> form("#connection-form", connection: attrs) |> render_submit()
  end
end
