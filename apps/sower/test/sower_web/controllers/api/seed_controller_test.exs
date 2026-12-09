defmodule SowerWeb.Api.SeedControllerTest do
  use SowerWeb.ConnCase, async: true

  setup %{conn: conn} do
    user = Sower.AccountsFixtures.user_fixture()
    Sower.Repo.put_org_id(user.org_id)

    {:ok, access_token} =
      Sower.Accounts.AccessToken.create(%{
        "description" => "test",
        "user_id" => user.id,
        "org_id" => user.org_id,
        "permissions" => [%{"role" => "seed:write"}, %{"role" => "seed:read"}]
      })

    conn =
      conn
      |> put_req_header("content-type", "application/json")
      |> put_req_header("authorization", "Bearer #{access_token.token}")

    %{conn: conn}
  end

  test "registers and looks up a package and a devshell with the same name", %{conn: conn} do
    name = "api-tool"
    package = "/nix/store/0123456789abcdfghijklmnpqrsvwxyz-api-tool"
    devshell = "/nix/store/1123456789abcdfghijklmnpqrsvwxyz-api-tool-shell"

    assert %{
             "sid" => package_sid,
             "name" => ^name,
             "seed_type" => "package",
             "artifact" => ^package
           } =
             conn
             |> post(~p"/api/v1/seeds", %{name: name, seed_type: "package", artifact: package})
             |> json_response(201)

    assert %{
             "sid" => devshell_sid,
             "name" => ^name,
             "seed_type" => "devshell",
             "artifact" => ^devshell
           } =
             conn
             |> post(~p"/api/v1/seeds", %{name: name, seed_type: "devshell", artifact: devshell})
             |> json_response(201)

    refute package_sid == devshell_sid

    for {seed_type, artifact, sid} <- [
          {"package", package, package_sid},
          {"devshell", devshell, devshell_sid}
        ] do
      assert %{"sid" => ^sid, "name" => ^name, "seed_type" => ^seed_type, "artifact" => ^artifact} =
               conn
               |> get(~p"/api/v1/seeds/latest?#{[name: name, seed_type: seed_type]}")
               |> json_response(200)
    end
  end
end
