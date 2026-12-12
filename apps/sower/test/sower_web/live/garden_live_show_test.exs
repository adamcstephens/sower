defmodule SowerWeb.GardenLive.ShowTest do
  use SowerWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import Sower.OrchestrationFixtures
  import Sower.SeedFixtures

  setup [:register_and_log_in_user]

  defp create_garden_with_subscription(user, seed_attrs \\ %{}) do
    Sower.Repo.put_org_id(user.org_id)
    garden = garden_fixture()

    seed = seed_fixture(seed_attrs)

    subscription =
      subscription_fixture(%{
        garden_id: garden.id,
        seed_name: seed.name,
        seed_type: seed.seed_type
      })

    %{garden: garden, subscription: subscription, seed: seed}
  end

  test "shows progress until the garden is deleted", %{conn: conn, user: user} do
    %{garden: garden} = create_garden_with_subscription(user)
    {:ok, view, _html} = live(conn, ~p"/gardens/#{garden}")

    view
    |> element(~s(button[data-confirm][phx-disable-with="Deleting..."]), "Delete")
    |> render_click()

    assert_redirect(view, ~p"/gardens")
    assert is_nil(Sower.Orchestration.get_garden_sid(garden.sid))
  end

  test "leaving the page while deletion is pending does not cancel it", %{conn: conn, user: user} do
    %{garden: garden} = create_garden_with_subscription(user)
    {:ok, view, _html} = live(conn, ~p"/gardens/#{garden}")

    ref =
      Sower.Repo.checkout(fn ->
        view |> element("button", "Delete") |> render_click()
        assert has_element?(view, "button[disabled]", "Deleting...")
        task = :sys.get_state(view.pid).socket.assigns.delete_task
        ref = Process.monitor(task.pid)
        Process.flag(:trap_exit, true)
        GenServer.stop(view.pid, {:shutdown, :left})
        ref
      end)

    assert_receive {:DOWN, ^ref, :process, _, :normal}, 1000
    assert is_nil(Sower.Orchestration.get_garden_sid(garden.sid))
  end

  test "shows deploy button when subscription has matching seed", %{conn: conn, user: user} do
    %{garden: garden} = create_garden_with_subscription(user)

    {:ok, show_live, _html} = live(conn, ~p"/gardens/#{garden}")

    assert has_element?(show_live, "button", "Deploy")
  end

  test "renders a breadcrumb trail from Gardens to the garden name", %{conn: conn, user: user} do
    %{garden: garden} = create_garden_with_subscription(user)

    {:ok, show_live, _html} = live(conn, ~p"/gardens/#{garden}")

    crumbs = show_live |> element(~s(nav[aria-label="Breadcrumb"])) |> render()

    assert crumbs =~ ~s(href="/gardens")
    assert crumbs =~ "Gardens"
    assert crumbs =~ garden.name
    assert crumbs =~ ~s(aria-current="page")
  end

  test "does not show deploy button when subscription has no matching seed", %{
    conn: conn,
    user: user
  } do
    Sower.Repo.put_org_id(user.org_id)
    garden = garden_fixture()

    subscription_fixture(%{
      garden_id: garden.id,
      seed_name: "nonexistent-seed",
      seed_type: "nixos"
    })

    {:ok, show_live, _html} = live(conn, ~p"/gardens/#{garden}")

    refute has_element?(show_live, "button", "Deploy")
  end

  test "live-updates version when garden report broadcast arrives", %{conn: conn, user: user} do
    Sower.Repo.put_org_id(user.org_id)
    garden = garden_fixture()

    {:ok, show_live, html} = live(conn, ~p"/gardens/#{garden}")
    assert html =~ "unknown"

    {:ok, _} =
      Sower.Orchestration.update_garden_report(
        garden,
        %SowerClient.Orchestration.GardenReport{version: "9.9.9"}
      )

    assert render(show_live) =~ "9.9.9"
  end

  test "live-updates seed generations when seeds report broadcast arrives", %{
    conn: conn,
    user: user
  } do
    Sower.Repo.put_org_id(user.org_id)
    garden = garden_fixture()
    seed = seed_fixture(%{name: "live-update-seed", seed_type: "nixos"})

    {:ok, show_live, html} = live(conn, ~p"/gardens/#{garden}")
    refute html =~ "live-update-seed"

    report = %SowerClient.Orchestration.GardenSeedsReport{
      profiles: [
        %SowerClient.Orchestration.GardenSeedProfile{
          profile_path: "/nix/var/nix/profiles/system",
          tags: %{},
          generations: [
            %SowerClient.Orchestration.GardenSeedGeneration{
              path: seed.artifact,
              link: "/nix/var/nix/profiles/system-1-link",
              created: DateTime.to_iso8601(DateTime.utc_now()),
              generation_number: 1,
              is_current: true
            }
          ]
        }
      ]
    }

    {:ok, :ok} = Sower.Orchestration.update_garden_seed_generations(report, garden)

    assert render(show_live) =~ "live-update-seed"
  end

  test "clicking deploy triggers deployment and redirects", %{conn: conn, user: user} do
    %{garden: garden, subscription: subscription} = create_garden_with_subscription(user)

    {:ok, show_live, _html} = live(conn, ~p"/gardens/#{garden}")

    show_live
    |> element("button[phx-value-subscription_sid=\"#{subscription.sid}\"]", "Deploy")
    |> render_click()

    # The deployment is async - wait for PubSub broadcast to trigger redirect
    deployment =
      eventually(fn ->
        [d | _] = Sower.Orchestration.list_deployments(garden, limit: 1)
        d
      end)

    assert_redirect(show_live, ~p"/deployments/#{deployment.sid}")
  end

  defp eventually(fun, retries \\ 20) do
    fun.()
  rescue
    _ ->
      if retries > 0 do
        Process.sleep(50)
        eventually(fun, retries - 1)
      else
        raise "eventually timed out"
      end
  catch
    _ ->
      if retries > 0 do
        Process.sleep(50)
        eventually(fun, retries - 1)
      else
        raise "eventually timed out"
      end
  end
end
