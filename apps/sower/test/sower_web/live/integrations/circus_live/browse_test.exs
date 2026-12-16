defmodule SowerWeb.Integrations.CircusLive.BrowseTest do
  use SowerWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  alias Sower.{CircusServer, Integrations}
  alias Sower.Orchestration.Seed

  @project "00000000-0000-4000-8000-000000000001"
  @jobset "00000000-0000-4000-8000-000000000002"
  @evaluation "00000000-0000-4000-8000-000000000003"
  @build "00000000-0000-4000-8000-000000000004"
  @time "2026-12-15T12:00:00Z"
  @artifact "/nix/store/00000000000000000000000000000000-library"
  @project_body ~s({"id":"#{@project}","name":"Sower","repository_url":"https://example.test/sower","cache_enabled":true})
  @jobset_body """
  {"id":"#{@jobset}","project_id":"#{@project}","name":"Releases","nix_expression":"packages",
  "enabled":true,"flake_mode":true,"only_build_latest":false,"trigger_mode":"source_change",
  "tag_pattern":"v*","systems":["x86_64-linux"]}
  """
  @evaluation_body """
  {"id":"#{@evaluation}","jobset_id":"#{@jobset}","commit_hash":"cafebabe","evaluation_time":"#{@time}",
  "status":"completed","trigger_kind":"manual","hidden":false,"pr_action":"tag:v1.2.3"}
  """
  @build_body """
  {"id":"#{@build}","evaluation_id":"#{@evaluation}","job_name":"image","system":"x86_64-linux",
  "drv_path":"/nix/store/image.drv","status":"succeeded","attempt":2,"created_at":"#{@time}",
  "is_aggregate":false,"signed":false,"outputs":{"doc":"#{@artifact}"},"build_output_path":"/nix/store/legacy"}
  """

  setup :register_and_log_in_user

  test "browses paged projects through to a build's provenance, outputs and products", %{
    conn: conn
  } do
    sid = connection(&respond/1)
    {:ok, view, _} = live(conn, ~p"/integrations/#{sid}")
    assert render_async(view, 5_000) =~ "https://example.test/sower"
    click(view, "Next")
    assert_patch(view, ~p"/integrations/#{sid}?offset=1")
    assert render_async(view, 5_000) =~ "Second project"
    click(view, "Previous")
    assert render_async(view, 5_000) =~ "Sower"
    click(view, "Sower")
    assert render_async(view, 5_000) =~ "v*"
    click(view, "Releases")
    html = render_async(view, 5_000)
    assert html =~ "v1.2.3"
    assert html =~ "manual"
    assert html =~ "completed"
    click(view, "cafebabe")
    assert render_async(view, 5_000) =~ "x86_64-linux"
    click(view, "image")
    html = render_async(view, 5_000)
    assert html =~ "cafebabe"
    assert html =~ "v1.2.3"
    assert html =~ "manual"
    refute html =~ "Unsigned"
    assert html =~ "/nix/store/image.drv"
    assert html =~ "/nix/store/legacy"
    assert has_element?(view, "#outputs tr", "doc")
    assert has_element?(view, "#outputs tr", @artifact)
    refute has_element?(view, "#outputs tr", "/nix/store/legacy")
    assert html =~ "image.iso"
    assert html =~ "1234"
    assert html =~ "application/octet-stream"
    assert html =~ "abcd1234"
    click(view, "Back to builds")
    render_async(view, 5_000)
    click(view, "Back to evaluations")
    assert render_async(view, 5_000) =~ "Releases"
  end

  test "reviews a named output without registering until explicitly confirmed", %{conn: conn} do
    sid = connection(&respond/1)
    {:ok, view, _} = live(conn, ~p"/integrations/#{sid}/builds/#{@build}?project=#{@project}")
    render_async(view, 5_000)
    preview(view)
    assert has_element?(view, "#seed-import", @artifact)
    assert has_element?(view, "#seed-import input[name=name][value=image]")
    assert has_element?(view, "#seed-import dt", "circus_project")
    assert has_element?(view, "#seed-import dd", @project)
    assert has_element?(view, "#seed-import dt", "circus_attempt")
    assert has_element?(view, "#seed-import", "cafebabe")
    view |> element("#seed-import button", "Cancel") |> render_click()
    refute has_element?(view, "#seed-import")
    refute Seed.get_by_artifact(@artifact)

    preview(view)
    render_submit(view, "confirm_import", %{"review" => "stale", "name" => "stale"})
    render_async(view, 5_000)
    refute Seed.get_by_artifact(@artifact)

    view |> form("#seed-import", name: "   ") |> render_submit()
    assert render_async(view, 5_000) =~ "Seed name"
    assert has_element?(view, "#seed-import [role=alert]")
    refute Seed.get_by_artifact(@artifact)

    view
    |> form("#seed-import", name: "release-docs")
    |> render_submit(%{"artifact" => "/nix/store/forged", "tags" => [], "output" => "out"})

    {path, flash} = assert_redirect(view, 5_000)
    seed = Seed.get_by_artifact(@artifact)
    assert path == ~p"/seeds/#{seed.sid}"
    assert flash["info"] =~ "imported"
    assert seed.name == "release-docs"
    assert seed.seed_type == "package"
    assert Enum.any?(seed.tags, &(&1.key == "output" and &1.value == "doc"))
    assert Enum.any?(seed.tags, &(&1.key == "circus_attempt" and &1.value == "2"))
    assert Enum.any?(seed.tags, &(&1.key == "circus_project" and &1.value == @project))
  end

  test "unnamed output shows the retained name and requires confirmation to merge", %{conn: conn} do
    seed = Seed.create!(%{name: "original", seed_type: "package", artifact: @artifact})

    body =
      @build_body
      |> String.replace(~s({"doc":"#{@artifact}"}), "{}")
      |> String.replace("/nix/store/legacy", @artifact)

    sid = connection(&respond(&1, body))
    {:ok, view, _} = live(conn, ~p"/integrations/#{sid}/builds/#{@build}")
    render_async(view, 5_000)
    preview(view)
    assert has_element?(view, "#seed-import", "Unnamed output")
    assert has_element?(view, "#seed-import", "original")
    assert has_element?(view, "#seed-import", "merge")
    assert has_element?(view, "#seed-import", "realtime")
    refute has_element?(view, "#seed-import input[name=name]")
    assert Seed.get_by_artifact(@artifact).tags == []

    view |> form("#seed-import") |> render_submit(%{"name" => "forged"})
    assert_redirect(view, ~p"/seeds/#{seed.sid}", 5_000)
    updated = Seed.get_by_artifact(@artifact)
    assert updated.name == "original"
    assert Enum.any?(updated.tags, &(&1.key == "circus_build" and &1.value == @build))
    refute Enum.any?(updated.tags, &(&1.key == "output"))
  end

  test "a concurrent registration requires reviewing the merge before confirming", %{conn: conn} do
    sid = connection(&respond/1)
    {:ok, view, _} = live(conn, ~p"/integrations/#{sid}/builds/#{@build}")
    render_async(view, 5_000)
    preview(view)
    Seed.create!(%{name: "other", seed_type: "package", artifact: @artifact})

    view |> form("#seed-import", name: "release") |> render_submit()
    render_async(view, 5_000)
    assert has_element?(view, "[role=alert]", "details changed")
    refute has_element?(view, "#seed-import")
    assert Seed.get_by_artifact(@artifact).tags == []

    preview(view)
    assert has_element?(view, "#seed-import", "other")
    refute has_element?(view, "#seed-import input[name=name]")
  end

  test "a late preview cannot replace the new route's outputs", %{conn: conn} do
    owner = self()

    sid =
      connection(fn
        %Plug.Conn{request_path: "/api/v1/projects/#{@project}/jobsets/#{@jobset}"} = conn ->
          send(owner, {:jobset_lookup, self()})
          assert_receive :continue, 5_000
          respond(conn)

        conn ->
          respond(conn)
      end)

    {:ok, view, _} = live(conn, ~p"/integrations/#{sid}/builds/#{@build}?project=#{@project}")
    render_async(view, 5_000)
    refute_received {:jobset_lookup, _}
    view |> element("button", "Import as seed") |> render_click()
    assert_receive {:jobset_lookup, server}, 5_000
    assert has_element?(view, "#seed-loading")
    render_patch(view, ~p"/integrations/#{sid}/builds/#{@build}")
    send(server, :continue)
    render_async(view, 5_000)
    assert has_element?(view, "#outputs")
    refute has_element?(view, "#seed-import")
  end

  test "redirects malformed connection IDs to integrations", %{conn: conn} do
    assert {:error,
            {:redirect, %{to: "/integrations", flash: %{"error" => "Connection not found"}}}} =
             live(conn, ~p"/integrations/not-a-connection")
  end

  test "does not request another organization's projects", %{conn: conn} do
    owner = self()
    Sower.AccountsFixtures.user_fixture()

    sid =
      connection(fn conn ->
        send(owner, :requested)
        send_resp(conn, 200, "{}")
      end)

    assert {:error, {:redirect, %{to: "/integrations"}}} = live(conn, ~p"/integrations/#{sid}")
    refute_received :requested
  end

  test "rejects invalid IDs and mismatched jobset parents before listing evaluations", %{
    conn: conn
  } do
    owner = self()

    sid =
      connection(fn conn ->
        send(owner, conn.request_path)
        send_resp(conn, 200, @jobset_body)
      end)

    {:ok, view, _} = live(conn, ~p"/integrations/#{sid}/builds/not-a-uuid")
    assert render_async(view, 5_000) =~ "not found"
    refute_received "/api/v1/" <> _
    {:ok, view, _} = live(conn, ~p"/integrations/#{sid}/projects/#{@build}/jobsets/#{@jobset}")
    assert render_async(view, 5_000) =~ "not found"
    assert_received "/api/v1/projects/" <> _
    refute_received "/api/v1/evaluations"
  end

  test "shows empty results and safe remote errors", %{conn: conn} do
    sid = connection(fn conn -> send_resp(conn, 200, page("", 0)) end)
    {:ok, view, _} = live(conn, ~p"/integrations/#{sid}")
    assert render_async(view, 5_000) =~ "No projects"
    sid = connection(fn conn -> send_resp(conn, 403, "private response") end)
    {:ok, view, _} = live(conn, ~p"/integrations/#{sid}")
    html = render_async(view, 5_000)
    assert html =~ "access"
    refute html =~ "private response"
    refute html =~ "circus_test"
  end

  defp preview(view) do
    view |> element("button", "Import as seed") |> render_click()
    render_async(view, 5_000)
    assert has_element?(view, "#seed-import")
  end

  defp click(view, text), do: view |> element("main a", text) |> render_click()

  defp connection(handler) do
    url =
      CircusServer.start(fn conn ->
        if get_req_header(conn, "authorization") == ["Bearer circus_test"] do
          handler.(conn)
        else
          send_resp(conn, 401, "")
        end
      end)

    {:ok, connection} =
      Integrations.create_connection(%{
        name: "CI #{System.unique_integer()}",
        provider: :circus,
        base_url: url,
        api_key: "circus_test"
      })

    connection.sid
  end

  defp page(body, total \\ 1, offset \\ 0),
    do: ~s({"items":[#{body}],"total":#{total},"limit":1,"offset":#{offset}})

  defp respond(%Plug.Conn{} = conn, build_body \\ @build_body) do
    body =
      case {conn.request_path, conn.query_params} do
        {"/api/v1/projects", %{"offset" => "0"}} ->
          page(@project_body, 2)

        {"/api/v1/projects", %{"offset" => "1"}} ->
          page(String.replace(@project_body, "Sower", "Second project"), 2, 1)

        {"/api/v1/projects/#{@project}", _} ->
          @project_body

        {"/api/v1/projects/#{@project}/jobsets", _} ->
          page(@jobset_body)

        {"/api/v1/projects/#{@project}/jobsets/#{@jobset}", _} ->
          @jobset_body

        {"/api/v1/evaluations", %{"jobset_id" => @jobset}} ->
          page(@evaluation_body)

        {"/api/v1/evaluations/#{@evaluation}", _} ->
          @evaluation_body

        {"/api/v1/builds", %{"evaluation_id" => @evaluation}} ->
          page(@build_body)

        {"/api/v1/builds/#{@build}", _} ->
          build_body

        {"/api/v1/builds/#{@build}/products", _} ->
          ~s([{"id":"product","build_id":"#{@build}","name":"image.iso","path":"/nix/store/image/image.iso","file_size":1234,"is_directory":false,"created_at":"#{@time}","content_type":"application/octet-stream","sha256_hash":"abcd1234"}])
      end

    send_resp(conn, 200, body)
  end
end
