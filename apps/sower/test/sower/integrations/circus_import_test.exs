defmodule Sower.Integrations.CircusImportTest do
  use Sower.DataCase, async: true
  use Oban.Testing, repo: Sower.Repo

  import Sower.AccountsFixtures

  alias Sower.Integrations
  alias Sower.Integrations.BuildSources.Circus.Import, as: SeedImport
  alias Sower.Orchestration.Seed
  alias Sower.Workers.RealtimeDeploy

  @path "/nix/store/00000000000000000000000000000000-circus-import"
  @project_id Ecto.UUID.generate()
  @jobset %Circus.Jobset{
    id: Ecto.UUID.generate(),
    project_id: @project_id,
    name: "main",
    nix_expression: "packages",
    enabled: true,
    flake_mode: true,
    only_build_latest: false,
    trigger_mode: "source_change"
  }
  @evaluation %Circus.Evaluation{
    id: Ecto.UUID.generate(),
    jobset_id: @jobset.id,
    commit_hash: "ab123",
    evaluation_time: "2026-12-01",
    status: "completed",
    trigger_kind: "source_change",
    source_scope: "branch:main",
    hidden: false
  }
  @build %Circus.Build{
    id: Ecto.UUID.generate(),
    evaluation_id: @evaluation.id,
    job_name: "x86_64-linux.library",
    system: "x86_64-linux",
    drv_path: @path <> ".drv",
    status: "succeeded",
    attempt: 1,
    created_at: "2026-12-01",
    is_aggregate: false,
    signed: false,
    outputs: %{"dev" => @path},
    build_output_path: @path <> "-legacy"
  }

  test "only successful nonaggregate package outputs are eligible; fallback is unnamed" do
    assert SeedImport.outputs(@build) == [{"dev", @path}]

    for outputs <- [nil, %{}] do
      assert SeedImport.outputs(%{@build | outputs: outputs}) == [{nil, @build.build_output_path}]
    end

    for path <- [
          "invalid",
          @path <> ".drv",
          @path <> "/bin",
          @path <> "\n",
          @path <> String.duplicate("a", 256)
        ] do
      assert SeedImport.outputs(%{@build | outputs: %{"out" => path}}) == []
    end

    assert SeedImport.outputs(%{@build | status: "failed"}) == []
    assert SeedImport.outputs(%{@build | is_aggregate: true}) == []
  end

  describe "manual registration" do
    setup do
      Repo.put_org_id(organization_fixture().org_id)
      routes = :ets.new(:routes, [:set, :protected])
      serve(routes, "builds/#{@build.id}", @build)
      serve(routes, "evaluations/#{@evaluation.id}", @evaluation)
      serve(routes, "projects/#{@project_id}/jobsets/#{@jobset.id}", @jobset)

      url =
        Sower.CircusServer.start(fn conn ->
          case :ets.lookup(routes, conn.request_path) do
            [{_, body}] -> Plug.Conn.send_resp(conn, 200, body)
            [] -> Plug.Conn.send_resp(conn, 404, "")
          end
        end)

      {:ok, connection} =
        Integrations.create_connection(%{name: "Builder", base_url: url, api_key: "reader"})

      %{connection: connection, routes: routes}
    end

    test "preview is read-only; confirmation registers and repeat merges without renaming", %{
      connection: connection,
      routes: routes
    } do
      assert {:ok, preview} = SeedImport.preview(connection, @build.id, @project_id, "dev")
      assert preview.name == "library"
      assert preview.artifact == @path
      assert preview.existing == nil

      assert Map.new(preview.tags, &{&1.key, &1.value}) == %{
               "git_rev" => "ab123",
               "git_branch" => "main",
               "system" => @build.system,
               "circus_project" => @project_id,
               "circus_connection" => connection.sid,
               "circus_evaluation" => @evaluation.id,
               "circus_jobset" => @jobset.id,
               "circus_build" => @build.id,
               "circus_attempt" => "1",
               "circus_job" => @build.job_name,
               "circus_trigger" => "source_change",
               "output" => "dev"
             }

      for name <- [nil, "   ", String.duplicate("x", 256), "bad\0name"] do
        assert {:error, :invalid_name} = SeedImport.confirm(connection, preview, name)
      end

      assert Seed.list() == []
      assert {:ok, seed} = SeedImport.confirm(connection, preview, "tools")
      assert seed.seed_type == "package"
      assert seed.name == "tools"
      assert seed.artifact == @path
      assert seed.org_id == Repo.get_org_id()
      assert_enqueued(worker: RealtimeDeploy, args: %{seed_id: seed.id, org_id: seed.org_id})

      serve(routes, "evaluations/#{@evaluation.id}", %{
        @evaluation
        | commit_hash: "cd456",
          source_scope: "tags",
          pr_action: "tag:v1"
      })

      assert {:ok, repeat} = SeedImport.preview(connection, @build.id, @project_id, "dev")
      assert repeat.name == "tools"
      assert repeat.existing.id == seed.id
      assert {:ok, merged} = SeedImport.confirm(connection, repeat, "rename")
      assert merged.id == seed.id
      assert merged.name == "tools"
      tags = Enum.map(merged.tags, &{&1.key, &1.value})
      assert {"git_rev", "ab123"} in tags
      assert {"git_rev", "cd456"} in tags
      assert {"git_branch", "main"} in tags
      assert {"git_tag", "v1"} in tags
      assert DateTime.after?(merged.updated_at, seed.updated_at)

      assert length(
               all_enqueued(
                 worker: RealtimeDeploy,
                 args: %{seed_id: seed.id, org_id: seed.org_id}
               )
             ) == 2
    end

    test "a direct manual build with no named outputs claims no inferred source or output", %{
      connection: connection,
      routes: routes
    } do
      serve(routes, "builds/#{@build.id}", %{@build | outputs: nil, system: nil})

      serve(routes, "evaluations/#{@evaluation.id}", %{
        @evaluation
        | trigger_kind: "manual",
          source_scope: "tags",
          pr_action: "tag:v1"
      })

      assert {:error, :ineligible} = SeedImport.preview(connection, @build.id, nil, "out")
      assert {:ok, preview} = SeedImport.preview(connection, @build.id, nil, nil)
      assert preview.artifact == @build.build_output_path
      assert preview.name == @build.job_name

      refute Enum.any?(
               preview.tags,
               &(&1.key in [
                   "circus_project",
                   "repo",
                   "attr",
                   "git_tag",
                   "git_branch",
                   "output",
                   "system"
                 ])
             )

      assert {:ok, _} = SeedImport.confirm(connection, preview, "tools")
    end

    test "verifies both the project and jobset IDs", %{connection: connection, routes: routes} do
      for jobset <- [
            %{@jobset | project_id: Ecto.UUID.generate()},
            %{@jobset | id: Ecto.UUID.generate()}
          ] do
        serve(routes, "projects/#{@project_id}/jobsets/#{@jobset.id}", jobset)

        assert {:error, :unavailable} =
                 SeedImport.preview(connection, @build.id, @project_id, "dev")
      end
    end

    test "an overlong suggestion can be corrected before confirmation", %{
      connection: connection,
      routes: routes
    } do
      suggestion = String.duplicate("é", 256)
      serve(routes, "builds/#{@build.id}", %{@build | job_name: suggestion})
      assert {:ok, preview} = SeedImport.preview(connection, @build.id, nil, "dev")
      assert preview.name == suggestion
      assert {:error, :invalid_name} = SeedImport.confirm(connection, preview, suggestion)
      corrected = String.duplicate("é", 255)
      assert {:ok, %Seed{name: ^corrected}} = SeedImport.confirm(connection, preview, corrected)
    end

    test "a newer attempt invalidates review even with the same ID and path", %{
      connection: connection,
      routes: routes
    } do
      assert {:ok, preview} = SeedImport.preview(connection, @build.id, nil, "dev")
      serve(routes, "builds/#{@build.id}", %{@build | attempt: @build.attempt + 1})
      assert {:error, :changed} = SeedImport.confirm(connection, preview, "tools")
      assert Seed.list() == []
    end

    test "rejects a substituted build or evaluation", %{connection: connection, routes: routes} do
      serve(routes, "builds/#{@build.id}", %{@build | id: Ecto.UUID.generate()})
      assert {:error, :unavailable} = SeedImport.preview(connection, @build.id, nil, "dev")

      serve(routes, "builds/#{@build.id}", @build)
      serve(routes, "evaluations/#{@evaluation.id}", %{@evaluation | id: Ecto.UUID.generate()})
      assert {:error, :unavailable} = SeedImport.preview(connection, @build.id, nil, "dev")
    end

    test "rejects provenance that cannot be indexed without truncating it", %{
      connection: connection,
      routes: routes
    } do
      for job <- ["bad\0job", String.duplicate("a", 2049)] do
        serve(routes, "builds/#{@build.id}", %{@build | job_name: job})
        assert {:error, :ineligible} = SeedImport.preview(connection, @build.id, nil, "dev")
      end
    end

    test "rechecks the selected path, connection and tenant before writing", %{
      connection: connection,
      routes: routes
    } do
      assert {:error, :ineligible} = SeedImport.preview(connection, @build.id, nil, nil)
      assert {:ok, preview} = SeedImport.preview(connection, @build.id, nil, "dev")
      serve(routes, "builds/#{@build.id}", %{@build | outputs: %{"dev" => @path <> "-changed"}})
      assert {:error, :changed} = SeedImport.confirm(connection, preview, "tools")
      serve(routes, "builds/#{@build.id}", @build)
      Repo.put_org_id(organization_fixture().org_id)
      assert {:error, :unavailable} = SeedImport.confirm(connection, preview, "tools")
      Repo.put_org_id(connection.org_id)
      assert {:ok, _} = Integrations.delete_connection(connection)
      assert {:error, :unavailable} = SeedImport.confirm(connection, preview, "tools")
      assert Seed.list() == []
    end

    test "a foreign artifact fails generically without touching its seed", %{
      connection: connection
    } do
      other = organization_fixture()
      Repo.put_org_id(other.org_id)
      seed = Seed.create!(%{name: "private", artifact: @path, seed_type: "package"})
      Repo.put_org_id(connection.org_id)
      assert {:ok, preview} = SeedImport.preview(connection, @build.id, nil, "dev")
      assert preview.existing == nil
      assert {:error, :conflict} = SeedImport.confirm(connection, preview, "tools")
      assert Seed.list() == []
      Repo.put_org_id(other.org_id)
      assert Seed.get_by_artifact(@path) == seed
    end

    test "a different type cannot be merged", %{connection: connection} do
      Seed.create!(%{name: "host", artifact: @path, seed_type: "nixos"})
      assert {:error, :conflict} = SeedImport.preview(connection, @build.id, nil, "dev")
    end
  end

  defp serve(routes, path, resource) do
    :ets.insert(routes, {"/api/v1/" <> path, Jason.encode!(Map.from_struct(resource))})
  end
end
