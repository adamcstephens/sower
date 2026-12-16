defmodule CircusTest do
  use ExUnit.Case, async: true

  @project_id "00000000-0000-4000-8000-000000000001"
  @jobset_id "00000000-0000-4000-8000-000000000002"
  @evaluation_id "00000000-0000-4000-8000-000000000003"
  @build_id "00000000-0000-4000-8000-000000000004"
  @product_id "00000000-0000-4000-8000-000000000005"
  @timestamp "2026-12-15T12:00:00Z"

  @project ~s({"id":"#{@project_id}","name":"sower","repository_url":"https://example.test/sower","cache_enabled":true})

  test "lists a typed project page over authenticated HTTP" do
    {url, request} = serve(200, page(@project, 4, 1, 2))

    client = Circus.new(base_url: url <> "/", api_key: "circus_test")

    refute inspect(client) =~ "circus_test"

    assert {:ok,
            %Circus.Page{
              items: [%Circus.Project{id: @project_id, name: "sower"}],
              total: 4,
              limit: 1,
              offset: 2
            }} = Circus.list_projects(client, limit: 1, offset: 2)

    assert_request(request, "/api/v1/projects", %{"limit" => "1", "offset" => "2"})
  end

  test "preserves a reverse proxy prefix without a trailing slash" do
    {url, request} = serve(200, @project)
    client = Circus.new(base_url: url <> "/ci", api_key: "circus_test")

    assert {:ok, %Circus.Project{id: @project_id, cache_enabled: true}} =
             Circus.get_project(client, @project_id)

    assert_request(request, "/ci/api/v1/projects/#{@project_id}")
  end

  test "lists and gets jobsets beneath their project" do
    body = """
    {"id":"#{@jobset_id}","project_id":"#{@project_id}","name":"main",
     "nix_expression":"packages","enabled":true,"flake_mode":true,
     "only_build_latest":false,"trigger_mode":"source_change","branch":"main"}
    """

    path = "/api/v1/projects/#{@project_id}/jobsets"
    {client, request} = client_for(200, page(body, 6, 1, 3))

    assert {:ok, %Circus.Page{items: [jobset], total: 6, limit: 1, offset: 3}} =
             Circus.list_jobsets(client, @project_id, limit: 1, offset: 3)

    assert %Circus.Jobset{
             id: @jobset_id,
             project_id: @project_id,
             branch: "main",
             only_build_latest: false,
             trigger_mode: "source_change"
           } = jobset

    assert_request(request, path, %{"limit" => "1", "offset" => "3"})

    {client, request} = client_for(200, body)
    assert {:ok, ^jobset} = Circus.get_jobset(client, @project_id, @jobset_id)
    assert_request(request, "#{path}/#{@jobset_id}")
  end

  test "filters evaluations and preserves source provenance in lists and details" do
    body = """
    {"id":"#{@evaluation_id}","jobset_id":"#{@jobset_id}","commit_hash":"aabbcc",
     "evaluation_time":"#{@timestamp}","status":"completed","trigger_kind":"source_change",
     "hidden":false,"inputs_hash":"ddeeff","source_scope":"tags",
     "source_base_commit":"112233","pr_action":"tag:v1.2.3","error_message":null}
    """

    path = "/api/v1/evaluations"
    {client, request} = client_for(200, page(body))
    opts = [jobset_id: @jobset_id, status: "completed", limit: 1]

    assert {:ok, %Circus.Page{items: [evaluation]}} =
             Circus.list_evaluations(client, opts)

    assert %Circus.Evaluation{
             id: @evaluation_id,
             jobset_id: @jobset_id,
             status: "completed",
             evaluation_time: @timestamp,
             inputs_hash: "ddeeff",
             source_scope: "tags",
             source_base_commit: "112233",
             pr_action: "tag:v1.2.3",
             error_message: nil
           } = evaluation

    assert_request(request, path, %{
      "jobset_id" => @jobset_id,
      "status" => "completed",
      "limit" => "1"
    })

    {client, request} = client_for(200, body)
    assert {:ok, ^evaluation} = Circus.get_evaluation(client, @evaluation_id)
    assert_request(request, "#{path}/#{@evaluation_id}")
  end

  test "filters builds and preserves named outputs independently of the legacy path" do
    body = """
    {"id":"#{@build_id}","evaluation_id":"#{@evaluation_id}","job_name":"image & docs",
     "drv_path":"/nix/store/example.drv","status":"succeeded","attempt":1,
     "created_at":"#{@timestamp}","is_aggregate":false,"signed":false,
     "system":"x86_64-linux","build_output_path":"/nix/store/legacy",
     "error_message":null,"outputs":{"out":"/nix/store/image","doc":"/nix/store/docs"}}
    """

    path = "/api/v1/builds"
    {client, request} = client_for(200, page(body))
    opts = [evaluation_id: @evaluation_id, system: "x86_64-linux", job_name: "image & docs"]

    assert {:ok, %Circus.Page{items: [build]}} =
             Circus.list_builds(client, opts)

    assert %Circus.Build{
             id: @build_id,
             evaluation_id: @evaluation_id,
             status: "succeeded",
             created_at: @timestamp,
             error_message: nil,
             build_output_path: "/nix/store/legacy",
             outputs: %{"out" => "/nix/store/image", "doc" => "/nix/store/docs"}
           } = build

    assert_request(request, path, %{
      "evaluation_id" => @evaluation_id,
      "system" => "x86_64-linux",
      "job_name" => "image & docs"
    })

    body = String.replace(body, ~s({"out":"/nix/store/image","doc":"/nix/store/docs"}), "null")
    {client, request} = client_for(200, body)

    assert {:ok,
            %Circus.Build{id: @build_id, outputs: nil, build_output_path: "/nix/store/legacy"}} =
             Circus.get_build(client, @build_id)

    assert_request(request, "#{path}/#{@build_id}")
  end

  test "lists build products from a bare array" do
    {client, request} =
      client_for(200, """
      [{"id":"#{@product_id}","build_id":"#{@build_id}","name":"image","path":"/nix/store/image",
        "file_size":1234,"is_directory":false,"created_at":"#{@timestamp}"}]
      """)

    assert {:ok,
            [
              %Circus.BuildProduct{
                id: @product_id,
                build_id: @build_id,
                file_size: 1234
              }
            ]} = Circus.list_build_products(client, @build_id)

    assert_request(request, "/api/v1/builds/#{@build_id}/products")
  end

  test "distinguishes HTTP errors, invalid JSON, and malformed successful responses" do
    for {status, body, kind} <- [
          {401, "", :http},
          {403, ~s({"error":"private response"}), :http},
          {200, "{", :decode},
          {200, page(~s({"id":"#{@project_id}"})), :decode}
        ] do
      {client, request} = client_for(status, body)

      assert {:error, %Circus.Error{kind: ^kind, status: ^status} = error} =
               Circus.list_projects(client)

      refute inspect(error) =~ "private response"
      assert_request(request, "/api/v1/projects")
    end
  end

  test "returns a transport error when the local server is unavailable" do
    {listener, url} = listen()
    :ok = :gen_tcp.close(listener)

    client = Circus.new(base_url: url, api_key: "circus_test")

    assert {:error, %Circus.Error{kind: :transport, status: nil, reason: reason}} =
             Circus.list_projects(client)

    assert reason != nil
  end

  defp page(items, total \\ 1, limit \\ 1, offset \\ 0) do
    ~s({"items":[#{items}],"total":#{total},"limit":#{limit},"offset":#{offset}})
  end

  defp client_for(status, body) do
    {url, request} = serve(status, body)
    {Circus.new(base_url: url, api_key: "circus_test"), request}
  end

  defp assert_request(request, path, query \\ %{}) do
    assert {"GET", target, [{"authorization", "Bearer circus_test"}]} = Task.await(request)
    assert %URI{path: ^path, query: encoded} = URI.parse(target)
    assert URI.decode_query(encoded || "") == query
  end

  defp serve(status, body) do
    {listener, url} = listen()

    request =
      Task.async(fn ->
        {:ok, socket} = :gen_tcp.accept(listener, 5_000)
        :ok = :gen_tcp.close(listener)

        {:ok, {:http_request, method, {:abs_path, target}, _version}} =
          :gen_tcp.recv(socket, 0, 5_000)

        auth = authorization_headers(socket, [])

        :ok =
          :gen_tcp.send(socket, [
            "HTTP/1.1 #{status} Test\r\nContent-Type: application/json\r\n",
            "Content-Length: #{byte_size(body)}\r\nConnection: close\r\n\r\n",
            body
          ])

        :ok = :gen_tcp.close(socket)
        {to_string(method), target, auth}
      end)

    {url, request}
  end

  defp listen do
    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, active: false, packet: :http_bin, ip: {127, 0, 0, 1}])

    {:ok, port} = :inet.port(listener)
    {listener, "http://127.0.0.1:#{port}"}
  end

  defp authorization_headers(socket, acc) do
    case :gen_tcp.recv(socket, 0, 5_000) do
      {:ok, {:http_header, _, :Authorization, _, value}} ->
        authorization_headers(socket, [{"authorization", value} | acc])

      {:ok, {:http_header, _, _, _, _}} ->
        authorization_headers(socket, acc)

      {:ok, :http_eoh} ->
        acc
    end
  end
end
