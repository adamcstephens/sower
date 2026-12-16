defmodule Sower.IntegrationsTest do
  use Sower.DataCase, async: true

  import Sower.AccountsFixtures

  alias Sower.Integrations
  alias Sower.Integrations.BuildSources.Circus

  @attrs %{name: "Builder", base_url: "https://build.example.org/proxy", api_key: "test-reader"}

  setup do
    Repo.put_org_id(organization_fixture().org_id)
    :ok
  end

  test "only the provider client receives the decrypted key" do
    assert {:ok, connection} = Integrations.create_connection(@attrs)
    assert connection.api_key == nil
    assert [^connection] = Integrations.list_connections()
    assert ^connection = Integrations.get_connection_sid(connection.sid)

    assert [[ciphertext]] =
             Repo.query!("SELECT api_key FROM integration_connections WHERE id = $1", [
               connection.id
             ]).rows

    refute ciphertext =~ @attrs.api_key
    assert {:ok, client} = Circus.client(connection)
    refute inspect(client) =~ @attrs.api_key
  end

  test "submitted keys stay out of forms, Phoenix logs and Ecto query telemetry" do
    attrs = %{"connection" => %{"api_key" => @attrs.api_key}}
    refute inspect(Phoenix.Logger.filter_values(attrs)) =~ @attrs.api_key
    assert {:error, invalid} = Integrations.create_connection(%{@attrs | name: ""})
    refute Map.has_key?(invalid.params, "api_key")
    refute Map.has_key?(invalid.changes, :api_key)

    ref = :telemetry_test.attach_event_handlers(self(), [[:sower, :repo, :query]])
    on_exit(fn -> :telemetry.detach(ref) end)
    assert {:ok, connection} = Integrations.create_connection(@attrs)
    assert {:ok, _} = Integrations.update_connection(connection, %{api_key: "rotated-reader"})
    assert_received {_, ^ref, _, %{source: "integration_connections", query: "SELECT" <> _}}
    refute_received {_, ^ref, _, %{source: "integration_connections", query: "INSERT" <> _}}
    refute_received {_, ^ref, _, %{source: "integration_connections", query: "UPDATE" <> _}}
  end

  test "blank edits retain the credential, explicit rotation replaces it, and redirects stop" do
    pid = self()

    url =
      Sower.CircusServer.start(fn conn ->
        send(
          pid,
          {conn.request_path, conn.query_params, Plug.Conn.get_req_header(conn, "authorization")}
        )

        case Plug.Conn.get_req_header(conn, "authorization") do
          ["Bearer test-reader"] ->
            Plug.Conn.send_resp(conn, 200, ~s({"items":[],"total":0,"limit":1,"offset":0}))

          _ ->
            conn
            |> Plug.Conn.put_resp_header("location", "/redirect")
            |> Plug.Conn.send_resp(302, "")
        end
      end)

    assert {:ok, connection} =
             Integrations.create_connection(%{@attrs | base_url: url <> "/proxy"})

    assert {:ok, renamed} =
             Integrations.update_connection(connection, %{name: "Renamed", api_key: " "})

    assert renamed.name == "Renamed"
    assert :ok = Circus.test_connection(renamed)
    assert_received {"/proxy/api/v1/projects", %{"limit" => "1"}, ["Bearer test-reader"]}

    assert {:ok, rotated} = Integrations.update_connection(renamed, %{api_key: "new-reader"})
    assert rotated.api_key == nil
    assert {:error, %Elixir.Circus.Error{status: 302}} = Circus.test_connection(renamed)
    assert_received {"/proxy/api/v1/projects", _, ["Bearer new-reader"]}
    refute_received {"/redirect", _, _}
  end

  test "keys cannot be retargeted by URL edits, including stale forms" do
    assert {:ok, connection} = Integrations.create_connection(@attrs)
    url = "https://another.example.org"

    assert {:error, invalid} =
             Integrations.update_connection(connection, %{base_url: url, api_key: ""})

    assert errors_on(invalid).api_key

    assert {:ok, moved} =
             Integrations.update_connection(connection, %{base_url: url, api_key: "replacement"})

    assert moved.base_url == url
    assert {:error, :not_found} = Circus.client(connection)

    assert {:error, _} =
             Integrations.update_connection(connection, %{api_key: "old-endpoint-key"})

    assert {:error, _} = Integrations.delete_connection(connection)
    assert ^moved = Integrations.get_connection_sid(connection.sid)
  end

  test "requires a name, endpoint and nonblank header-safe API key" do
    assert {:error, invalid} = Integrations.create_connection(%{api_key: " "})
    assert %{name: _, base_url: _, api_key: _} = errors_on(invalid)

    assert {:error, invalid} =
             Integrations.create_connection(%{@attrs | api_key: "x\r\nInjected: x"})

    assert errors_on(invalid).api_key
  end

  test "accepts HTTPS and test loopback HTTP, rejecting ambiguous or insecure endpoints" do
    for url <- [
          "https://private:9443/prefix",
          "http://localhost",
          "http://[::1]:8000",
          "http://127.0.0.2"
        ] do
      assert {:ok, _} = Integrations.create_connection(%{@attrs | base_url: url})
    end

    for url <- [
          "foo",
          "https:///path",
          "http://localhost.example",
          "http://127.0.0.1.evil",
          "http://10.0.0.1",
          "https://user@host",
          "https://host?x",
          "https://host#anchor",
          "https://host:0",
          "https://host:65536",
          "ftp://host"
        ] do
      assert {:error, invalid} = Integrations.create_connection(%{@attrs | base_url: url})
      assert errors_on(invalid).base_url
    end
  end

  test "tenant and provider are server-controlled across the connection lifecycle" do
    other = organization_fixture()
    attrs = Map.merge(@attrs, %{org_id: other.org_id, provider: "unknown"})
    assert {:ok, connection} = Integrations.create_connection(attrs)
    assert connection.org_id == Repo.get_org_id()
    assert connection.provider == :circus
    Repo.put_org_id(other.org_id)
    assert Integrations.list_connections() == []
    refute Integrations.get_connection_sid(connection.sid)
    assert {:error, :not_found} = Circus.client(connection)
    assert {:error, _} = Integrations.update_connection(connection, %{name: "Changed"})
    assert {:error, _} = Integrations.delete_connection(connection)
    Repo.put_org_id(connection.org_id)
    assert ^connection = Integrations.get_connection_sid(connection.sid)
    assert {:ok, _} = Integrations.delete_connection(connection)
    assert {:error, :not_found} = Circus.test_connection(connection)
  end
end
