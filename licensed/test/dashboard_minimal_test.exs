defmodule Authmk.DashboardMinimalTest do
  # The dashboard of an app with few plugins: what it doesn't have is empty
  # or not found, never a crash. And an app that decides itself who gets in.
  use Authmk.EmulationCase, async: true

  import Authmk.Test.DashboardHelpers

  alias Authmk.Testing

  defmodule Auth do
    use Authmk,
      otp_app: :authmk,
      repo: Authmk.Test.Repo,
      base_url: "http://localhost:4000",
      background: :inline,
      rate_limit: [enabled: false],
      disabled_paths: ["/admin/impersonate-user"],
      plugins: [Authmk.Plugins.EmailPassword, Authmk.Plugins.Admin]
  end

  defmodule OwnRulesAuth do
    use Authmk,
      otp_app: :authmk,
      repo: Authmk.Test.Repo,
      base_url: "http://localhost:4000",
      background: :inline,
      rate_limit: [enabled: false],
      plugins: [Authmk.Plugins.EmailPassword]

    def staff?(user, __MODULE__), do: String.ends_with?(user.email, "@staff.example")
  end

  describe "without optional plugins" do
    @describetag auth: Auth

    setup do
      %{
        admin: Testing.create_user(Auth, email: "admin@example.com", role: "admin"),
        ada: Testing.create_user(Auth, email: "ada@example.com", name: "Ada")
      }
    end

    test "the home page leaves out what the app doesn't have", %{admin: admin} do
      {200, overview} = get_json(Auth, "overview", admin)
      totals = overview["totals"]
      assert totals["users"] == 2

      for key <- ~w(two_factor_users organizations service_accounts active_service_accounts),
          do: assert({key, nil} == {key, Map.fetch!(totals, key)})
    end

    test "lists of things it doesn't have are empty", %{admin: admin} do
      assert {200, %{"users" => []}} = get_json(Auth, "users?status=two_factor", admin)
      assert {200, %{"events" => [], "total" => 0}} = get_json(Auth, "events", admin)
      assert {200, %{"service_accounts" => []}} = get_json(Auth, "service-accounts", admin)
      assert {200, %{"providers" => [], "connections" => []}} = get_json(Auth, "sso", admin)
    end

    test "its pages and actions aren't found", %{admin: admin} do
      for path <- ~w(branding organizations organizations/options payments),
          do: assert({path, 404} == {path, elem(get_json(Auth, path, admin), 0)})

      assert {404, _} = post_json(Auth, "branding", admin, %{app_name: "X"})
    end

    test "a user's page has no factors, keys, subscriptions or events", %{admin: admin, ada: ada} do
      {200, detail} = get_json(Auth, "users/#{ada.id}", admin)
      assert detail["user"]["email"] == "ada@example.com"

      assert detail["two_factor"] ==
               %{
                 "enabled" => false,
                 "authenticator_app" => false,
                 "passkeys" => [],
                 "phone_number" => nil
               }

      assert {[], [], []} ==
               {detail["api_keys"], detail["subscriptions"], detail["events"]}
    end

    test "an action the app turned off says so", %{admin: admin, ada: ada} do
      assert {404, %{"error" => %{"code" => "not_available"}}} =
               post_json(Auth, "users/#{ada.id}/impersonate", admin)

      assert Testing.list_sessions(Auth, ada) == []
    end

    test "a broken offset starts at the first page", %{admin: admin} do
      {200, %{"users" => first}} = get_json(Auth, "users", admin)

      for offset <- ["-1", "x", "1x"] do
        assert {200, %{"users" => ^first, "has_more" => false}} =
                 get_json(Auth, "users?offset=#{offset}", admin)
      end

      assert {200, %{"users" => [_one]}} = get_json(Auth, "users?offset=1", admin)
    end

    test "ids that can't be ids aren't found", %{admin: admin} do
      assert {404, %{"error" => %{"message" => "No such user."}}} =
               get_json(Auth, "users/nope", admin)

      assert {404, _} = post_json(Auth, "users/nope/ban", admin)
    end
  end

  describe "with can_access" do
    @describetag auth: OwnRulesAuth

    defp get_as(user, path) do
      conn = Plug.Test.conn(:get, "/admin/api/" <> path)
      conn = Testing.sign_in(conn, OwnRulesAuth, user)
      opts = Authmk.Dashboard.init(auth: OwnRulesAuth, can_access: {OwnRulesAuth, :staff?})
      conn = Plug.forward(conn, tl(conn.path_info), Authmk.Dashboard, opts)
      {conn.status, JSON.decode!(conn.resp_body)}
    end

    test "the app's function decides who gets in; without Admin they only look" do
      staff = Testing.create_user(OwnRulesAuth, email: "grace@staff.example")
      ada = Testing.create_user(OwnRulesAuth, email: "ada@example.com")

      assert {403, _} = get_as(ada, "me")
      {200, me} = get_as(staff, "me")
      assert me["roles"] == []
      assert me["can"] |> Map.values() |> Enum.uniq() == [false]

      assert {200, %{"users" => [_, _]}} = get_as(staff, "users")
      # Nobody can be banned without the Admin plugin.
      assert {200, %{"users" => []}} = get_as(staff, "users?status=banned")
    end
  end
end
