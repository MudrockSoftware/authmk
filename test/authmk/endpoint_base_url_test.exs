defmodule Authmk.EndpointBaseURLTest do
  # Apps that serve authmk under each tenant's own path build their links
  # there too.
  use Authmk.EmulationCase, async: true

  defmodule Auth do
    use Authmk,
      otp_app: :authmk,
      repo: Authmk.Test.Repo,
      base_url: "http://localhost:4000",
      background: :inline,
      rate_limit: [enabled: false],
      tenant: &__MODULE__.tenant/1,
      endpoint_base_url: &__MODULE__.endpoint_base_url/1,
      email_verification: [send_on_sign_up: true],
      plugins: [
        Authmk.Plugins.EmailPassword,
        {Authmk.Plugins.MagicLink, send_magic_link: &__MODULE__.send_magic_link/2}
      ]

    def tenant(conn), do: conn |> Plug.Conn.get_req_header("x-tenant") |> List.first()

    def endpoint_base_url(%{tenant: nil}), do: "http://localhost:4000/auth"
    def endpoint_base_url(%{tenant: tenant}), do: "http://localhost:4000/orgs/#{tenant}/auth/"

    def send_magic_link(%{url: url}, ctx), do: send(self(), {:magic_link, url, ctx.tenant})

    def send_verification_email(%{url: url}, _ctx), do: send(self(), {:verification, url})
  end

  @moduletag auth: Auth

  defp in_tenant(browser, tenant), do: %{browser | headers: [{"x-tenant", tenant}]}

  test "a magic link opens in the tenant it was asked for", %{browser: browser} do
    {_browser, _user} = sign_up(browser)
    acme = in_tenant(browser, "acme")
    {acme, conn} = post(acme, "/sign-in/magic-link", %{email: "ada@example.com"})
    assert json(conn) == %{"status" => true}

    assert_received {:magic_link, url, "acme"}
    assert url =~ "http://localhost:4000/orgs/acme/auth/magic-link/verify?token="

    %URI{query: query} = URI.parse(url)
    {_acme, conn} = get(acme, "/magic-link/verify", URI.decode_query(query))
    assert json(conn)["user"]["email"] == "ada@example.com"
  end

  test "so does email verification; without a tenant, the default", %{browser: browser} do
    {_browser, _conn} =
      post(in_tenant(browser, "globex"), "/sign-up/email", %{
        email: "grace@example.com",
        password: "correct horse",
        name: "Grace"
      })

    assert_received {:verification, url}
    assert url =~ "http://localhost:4000/orgs/globex/auth/verify-email?token="

    {_browser, _conn} =
      post(browser, "/sign-up/email", %{
        email: "linus@example.com",
        password: "correct horse",
        name: "Linus"
      })

    assert_received {:verification, url}
    assert url =~ "http://localhost:4000/auth/verify-email?token="
  end

  test "endpoint telemetry says which tenant", %{browser: browser} do
    ref = :telemetry_test.attach_event_handlers(self(), [[:authmk, :endpoint, :stop]])
    {_acme, _conn} = get(in_tenant(browser, "acme"), "/get-session")

    assert_received {[:authmk, :endpoint, :stop], ^ref, _measurements,
                     %{endpoint: :get_session, tenant: "acme"}}
  end
end
