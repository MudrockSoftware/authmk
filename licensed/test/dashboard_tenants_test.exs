defmodule Authmk.DashboardTenantsTest do
  # Audit log with `tenants: true` keeps a tenant per event. The dashboard
  # serves the whole app: it lists every tenant's events.
  use Authmk.EmulationCase, async: true

  import Authmk.Test.DashboardHelpers

  alias Authmk.Test.Browser
  alias Authmk.Testing

  defmodule Auth do
    use Authmk,
      otp_app: :authmk,
      repo: Authmk.Test.Repo,
      base_url: "http://localhost:4000",
      background: :inline,
      rate_limit: [enabled: false],
      tenant: &__MODULE__.tenant/1,
      plugins: [
        Authmk.Plugins.EmailPassword,
        Authmk.Plugins.Admin,
        {Authmk.Plugins.AuditLog, tenants: true}
      ]

    def tenant(conn), do: conn |> Plug.Conn.get_req_header("x-tenant") |> List.first()
  end

  @moduletag auth: Auth

  # Regression: the dashboard listed only events without a tenant.
  test "events of a tenant show on the events page and on the user's page" do
    admin = Testing.create_user(Auth, email: "admin@example.com", role: "admin")
    in_acme = %{Browser.new(Auth) | headers: [{"x-tenant", "acme"}]}
    {_browser, ada} = sign_up(in_acme, %{email: "ada@acme.example"})

    {200, %{"events" => events}} = get_json(Auth, "events?user_id=#{ada["id"]}", admin)
    assert Enum.any?(events, &(&1["tenant"] == "acme"))

    {200, detail} = get_json(Auth, "users/#{ada["id"]}", admin)
    assert Enum.any?(detail["events"], &(&1["tenant"] == "acme"))
  end
end
