defmodule SowerWeb.Settings.AccessTokenLiveTest do
  use SowerWeb.ConnCase

  import Phoenix.LiveViewTest
  import Sower.AccountsFixtures

  @create_attrs %{
    description: "test",
    permissions: ["seed:read", "seed:write"]
  }
  @update_attrs %{
    description: "second",
    regenerate: true,
    permissions: ["nix-cache:read"]
  }
  @invalid_attrs %{
    description: ""
  }

  defp create_access_token(context) do
    access_token = access_token_fixture(%{"user_id" => context.user.id})
    %{access_token: access_token}
  end

  describe "Index" do
    setup [:register_and_log_in_user, :create_access_token]

    test "lists all access-tokens", %{conn: conn} do
      {:ok, _index_live, html} = live(conn, ~p"/settings/access-tokens")

      assert html =~ "Listing Access-tokens"
    end

    test "saves new access_token", %{conn: conn} do
      {:ok, index_live, _html} = live(conn, ~p"/settings/access-tokens")

      assert index_live |> element("a", "New Token") |> render_click() =~
               "New Token"

      assert_patch(index_live, ~p"/settings/access-tokens/new")

      assert index_live
             |> form("#access_token-form", access_token: @invalid_attrs)
             |> render_change() =~ "can&#39;t be blank"

      assert index_live
             |> form("#access_token-form", access_token: @create_attrs)
             |> render_submit()

      assert_redirect(index_live)
    end

    test "updates access_token in listing", %{conn: conn, access_token: access_token} do
      {:ok, index_live, _html} = live(conn, ~p"/settings/access-tokens")

      assert index_live
             |> element("#access_tokens-#{access_token.id} a", "Edit")
             |> render_click() =~ "Edit"

      assert_patch(index_live, ~p"/settings/access-tokens/#{access_token}/edit")

      assert index_live
             |> form("#access_token-form", access_token: @invalid_attrs)
             |> render_change() =~ "can&#39;t be blank"

      assert index_live
             |> form("#access_token-form", access_token: @update_attrs)
             |> render_submit()

      assert_patch(index_live, ~p"/settings/access-tokens")

      html = render(index_live)
      assert html =~ "Copy this token now! It will not be stored nor shown again."
    end

    test "deletes access_token in listing", %{conn: conn, access_token: access_token} do
      {:ok, index_live, _html} = live(conn, ~p"/settings/access-tokens")

      assert index_live
             |> element("#access_tokens-#{access_token.id} a", "Delete")
             |> render_click()

      refute has_element?(index_live, "#access_tokens-#{access_token.id}")
    end
  end

  describe "Permissions changeset" do
    setup [:register_and_log_in_user]

    test "creates token with permissions from flat list", %{user: user} do
      {:ok, token} =
        Sower.Accounts.AccessToken.create(%{
          "description" => "test",
          "user_id" => user.id,
          "org_id" => user.org_id,
          "permissions" => ["seed:read", "garden:register"]
        })

      roles = Enum.map(token.permissions, & &1.role)
      assert :"seed:read" in roles
      assert :"garden:register" in roles
      assert length(roles) == 2
    end

    test "creates token with empty permissions", %{user: user} do
      {:ok, token} =
        Sower.Accounts.AccessToken.create(%{
          "description" => "test",
          "user_id" => user.id,
          "org_id" => user.org_id,
          "permissions" => [""]
        })

      assert token.permissions == []
    end

    test "updates token permissions", %{user: user} do
      {:ok, token} =
        Sower.Accounts.AccessToken.create(%{
          "description" => "test",
          "user_id" => user.id,
          "org_id" => user.org_id,
          "permissions" => ["seed:read"]
        })

      {:ok, updated} =
        Sower.Accounts.AccessToken.update(token, %{
          "permissions" => ["nix-cache:read", "garden:register"]
        })

      roles = Enum.map(updated.permissions, & &1.role)
      assert :"nix-cache:read" in roles
      assert :"garden:register" in roles
      refute :"seed:read" in roles
    end
  end

  describe "Show" do
    setup [:register_and_log_in_user, :create_access_token]

    test "displays access_token", %{conn: conn, access_token: access_token} do
      {:ok, _show_live, html} = live(conn, ~p"/settings/access-tokens/#{access_token}")

      assert html =~ "Show Access token"
      refute html =~ "Back to"
    end

    test "updates access_token within modal", %{conn: conn, access_token: access_token} do
      {:ok, show_live, _html} = live(conn, ~p"/settings/access-tokens/#{access_token}")

      assert show_live |> element("a", "Edit") |> render_click() =~
               "Edit Access token"

      assert_patch(show_live, ~p"/settings/access-tokens/#{access_token}/show/edit")

      assert show_live
             |> form("#access_token-form", access_token: @invalid_attrs)
             |> render_change() =~ "can&#39;t be blank"

      assert show_live
             |> form("#access_token-form", access_token: @update_attrs)
             |> render_submit()

      assert_patch(show_live, ~p"/settings/access-tokens/#{access_token}")

      html = render(show_live)
      assert html =~ "Copy this token now! It will not be stored nor shown again."
    end

    test "deletes access_token within model", %{conn: conn, access_token: access_token} do
      {:ok, show_live, _html} = live(conn, ~p"/settings/access-tokens/#{access_token}")

      assert show_live
             |> element("a", "Delete")
             |> render_click()

      assert_redirect(show_live)
    end
  end
end
