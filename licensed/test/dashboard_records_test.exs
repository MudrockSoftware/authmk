defmodule Authmk.DashboardRecordsTest do
  # What the dashboard shows of a customer: a user's factors, keys and
  # subscriptions, an organization's subscriptions and SSO, and analytics
  # counted from sessions in an app without the audit log.
  use Authmk.EmulationCase, async: true

  import Authmk.Test.DashboardHelpers

  alias Authmk.{Context, Store, Testing}
  alias Authmk.Plugins.{APIKey, Organization}
  alias Authmk.Test.Browser
  alias Authmk.Testing.FakeAuthenticator

  defmodule Auth do
    use Authmk,
      otp_app: :authmk,
      repo: Authmk.Test.Repo,
      base_url: "http://localhost:4000",
      background: :inline,
      rate_limit: [enabled: false],
      advanced: [http_options: [plug: {Req.Test, __MODULE__}]],
      plugins: [
        Authmk.Plugins.EmailPassword,
        Authmk.Plugins.Admin,
        Authmk.Plugins.Organization,
        Authmk.Plugins.TwoFactor,
        Authmk.Plugins.Passkey,
        Authmk.Plugins.APIKey,
        {Authmk.Plugins.SSO,
         can_manage: &__MODULE__.can_manage?/3, resolve_host: &__MODULE__.resolve_host/1},
        {Authmk.Plugins.PhoneNumber, send_otp: &__MODULE__.send_sms/2},
        {Authmk.Plugins.Stripe,
         api_key: "sk_test",
         webhook_secret: "whsec_test",
         organizations: true,
         plans: [[name: "pro", id: "price_pro", amount: 2_000, currency: "usd"]]}
      ]

    def can_manage?(_action, _organization_id, _ctx), do: true
    def resolve_host(_host), do: {:ok, [{203, 0, 113, 10}]}
    def send_sms(data, _ctx), do: send(self(), {:sms, data})
  end

  @moduletag auth: Auth

  setup %{browser: browser} do
    {browser, user} = sign_up(browser)
    ada = Testing.get_user_by(Auth, id: user["id"])
    admin = Testing.create_user(Auth, email: "admin@example.com", role: "admin")
    {:ok, acme} = Organization.create_organization(Auth, %{name: "Acme", slug: "acme"}, ada.id)
    %{browser: browser, ada: ada, admin: admin, acme: acme}
  end

  defp subscribe(type, id) do
    {:ok, subscription} =
      Store.insert(Context.new(Auth.config()), :subscription, %{
        provider: "stripe",
        reference_type: type,
        reference_id: to_string(id),
        customer_id: "cus_#{type}",
        provider_subscription_id: "sub_#{type}",
        price_id: "price_pro",
        plan: "pro",
        status: "active"
      })

    to_string(subscription.id)
  end

  test "a user's passkeys, phone number, API keys and subscriptions", %{
    browser: browser,
    ada: ada,
    admin: admin,
    acme: acme
  } do
    {browser, conn} = Browser.post(browser, "/passkey/generate-register-options", %{})
    response = FakeAuthenticator.register(FakeAuthenticator.new(), Browser.json(conn))

    {_browser, conn} =
      Browser.post(browser, "/passkey/verify-registration", %{response: response, name: "Laptop"})

    assert conn.status == 200

    {:ok, %{key: key}} =
      APIKey.create(Auth, %{user_id: ada.id, name: "CI", permissions: %{"files" => ["read"]}})

    {:ok, _plain} = APIKey.create(Auth, %{user_id: ada.id, name: "Plain"})
    mine = subscribe("user", ada.id)
    subscribe("organization", acme.id)

    conn = api(Auth, :get, "users/#{ada.id}", admin)
    detail = JSON.decode!(conn.resp_body)

    assert %{"passkeys" => [%{"name" => "Laptop"}], "phone_number" => false} =
             detail["two_factor"]

    # What each key may do, but never the key.
    keys = Map.new(detail["api_keys"], &{&1["name"], &1["permissions"]})
    assert keys == %{"CI" => %{"files" => ["read"]}, "Plain" => %{}}
    refute conn.resp_body =~ key

    # Hers, not her organization's.
    assert [%{"id" => ^mine, "plan" => "pro", "status" => "active"}] = detail["subscriptions"]
  end

  test "an organization's subscriptions, SSO providers and place in the filters", %{
    browser: browser,
    ada: ada,
    admin: admin,
    acme: acme
  } do
    subscribe("user", ada.id)
    theirs = subscribe("organization", acme.id)

    Req.Test.stub(Auth, fn conn ->
      Req.Test.json(conn, %{
        "issuer" => "https://idp.acme.example",
        "authorization_endpoint" => "https://idp.acme.example/authorize",
        "token_endpoint" => "https://idp.acme.example/token",
        "jwks_uri" => "https://idp.acme.example/jwks"
      })
    end)

    {_browser, conn} =
      Browser.post(browser, "/sso/register", %{
        provider_id: "acme-okta",
        issuer: "https://idp.acme.example",
        domain: "acme.example",
        organization_id: to_string(acme.id),
        oidc_config: %{client_id: "okta-id", client_secret: "okta-secret"}
      })

    assert conn.status == 200

    {200, detail} = get_json(Auth, "organizations/#{acme.id}", admin)
    assert [%{"id" => ^theirs}] = detail["subscriptions"]

    conn = api(Auth, :get, "sso", admin)
    acme_id = to_string(acme.id)

    assert %{
             "providers" => [
               %{
                 "provider_id" => "acme-okta",
                 "issuer" => "https://idp.acme.example",
                 "domain" => "acme.example",
                 "organization_id" => ^acme_id
               }
             ]
           } = JSON.decode!(conn.resp_body)

    refute conn.resp_body =~ "okta-secret"

    assert {200, %{"organizations" => [%{"id" => ^acme_id, "name" => "Acme"}]}} =
             get_json(Auth, "organizations/options", admin)

    assert {200, %{"organizations" => []}} =
             get_json(Auth, "organizations?search=nobody", admin)

    # The payments page can be asked for organizations alone.
    assert {200, %{"subscriptions" => [%{"id" => ^theirs, "reference_name" => "Acme"}]}} =
             get_json(Auth, "payments/subscriptions?reference_type=organization", admin)
  end

  test "analytics from sessions, for one organization's members", %{
    ada: ada,
    admin: admin,
    acme: acme
  } do
    Testing.create_session(Auth, ada)
    outsider = Testing.create_user(Auth, email: "eve@example.com")
    Testing.create_session(Auth, outsider)

    {200, report} = get_json(Auth, "analytics?organization_id=#{acme.id}", admin)
    assert report["source"] == "sessions"
    # Ada's sign-up and her other session, once as a person.
    assert List.last(report["sign_ins"])["count"] == 2
    assert List.last(report["active_users"])["count"] == 1
    assert List.last(report["sign_ups"])["count"] == 1
    assert report["adoption"]["users"] == 1
    # Only the audit log knows these.
    assert {nil, nil} == {report["sign_ins_by_method"], report["failed_sign_ins"]}

    {200, nobody} = get_json(Auth, "analytics?organization_id=999999", admin)

    for series <- ~w(sign_ins active_users sign_ups),
        do: assert(Enum.all?(nobody[series], &(&1["count"] == 0)))
  end

  test "date ranges the wrong way round are refused", %{admin: admin} do
    for path <- ~w(analytics payments) do
      assert {400, %{"error" => %{"code" => "invalid_range", "message" => message}}} =
               get_json(Auth, path <> "?from=2026-02-01&to=2026-01-01", admin)

      assert message == "The range starts after it ends."
    end

    assert {400, _} = get_json(Auth, "payments?from=yesterday", admin)
    assert {404, _} = get_json(Auth, "payments/refunds", admin)
  end
end
