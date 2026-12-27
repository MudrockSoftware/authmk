defmodule Authmk.SSORefusalsTest do
  # Who may manage providers, and OpenID Connect sign-ins that fail. The
  # flow itself is in sso_test.
  use Authmk.EmulationCase, async: true

  alias Authmk.Test.{Browser, FakeProvider, SAMLIdP}

  @issuer "https://idp.acme.example"

  defmodule Auth do
    use Authmk,
      otp_app: :authmk,
      repo: Authmk.Test.Repo,
      base_url: "http://localhost:4000",
      background: :inline,
      rate_limit: [enabled: false],
      advanced: [http_options: [plug: {Req.Test, __MODULE__}, retry: false]],
      plugins: [
        Authmk.Plugins.EmailPassword,
        {Authmk.Plugins.SSO,
         can_manage: &__MODULE__.can_manage?/3,
         default_providers: [
           [
             provider_id: "globex",
             issuer: "https://idp.acme.example",
             client_id: "globex-id",
             client_secret: "client-secret",
             domain: "globex.example"
           ]
         ]}
      ]

    def can_manage?(_action, "acme", %{user: user}), do: user.email == "admin@acme.example"
  end

  defmodule OwnersOnlyAuth do
    use Authmk,
      otp_app: :authmk,
      repo: Authmk.Test.Repo,
      base_url: "http://localhost:4000",
      background: :inline,
      rate_limit: [enabled: false],
      plugins: [Authmk.Plugins.EmailPassword, Authmk.Plugins.SSO]
  end

  @moduletag auth: Auth

  @document %{
    "issuer" => @issuer,
    "authorization_endpoint" => @issuer <> "/authorize",
    "token_endpoint" => @issuer <> "/token",
    "userinfo_endpoint" => @issuer <> "/userinfo",
    "jwks_uri" => @issuer <> "/jwks"
  }

  defp register(browser, provider_id, params \\ %{}) do
    saml = %{
      entity_id: "https://idp.example",
      sso_url: "https://idp.example/sso",
      certificate: SAMLIdP.certificate()
    }

    params = Map.merge(%{provider_id: provider_id, saml_config: saml}, params)
    post(browser, "/sso/register", params)
  end

  defp error(conn), do: json(conn)["error"]["code"]

  @manage ["/sso/delete-provider", "/sso/request-domain-verification", "/sso/verify-domain"]

  test "only its owner manages a provider, and nobody one from config", %{browser: browser} do
    {owner, _user} = sign_up(browser)
    {owner, conn} = register(owner, "mine", %{domain: "mine.example"})
    assert json(conn)["provider_id"] == "mine"
    {other, _user} = sign_up(Browser.new(Auth), %{email: "eve@example.com"})

    for path <- @manage, provider_id <- ["mine", "globex", "nobody"] do
      {_other, conn} = post(other, path, %{provider_id: provider_id})
      assert {conn.status, error(conn)} == {404, "sso_provider_not_found"}
    end

    # Someone else's list doesn't show it; the owner's does.
    {_other, conn} = get(other, "/sso/providers")
    refute "mine" in Enum.map(json(conn), & &1["provider_id"])
    {owner, conn} = get(owner, "/sso/providers")
    assert "mine" in Enum.map(json(conn), & &1["provider_id"])

    {_owner, conn} = post(owner, "/sso/delete-provider", %{provider_id: "mine"})
    assert json(conn) == %{"success" => true}
  end

  test "an organization's provider: only those the app allows", %{browser: browser} do
    {admin, _user} = sign_up(browser, %{email: "admin@acme.example"})
    {admin, conn} = register(admin, "acme", %{organization_id: "acme"})
    assert json(conn)["organization_id"] == "acme"
    {member, _user} = sign_up(Browser.new(Auth), %{email: "eve@acme.example"})

    for path <- @manage do
      {_member, conn} = post(member, path, %{provider_id: "acme"})
      assert {conn.status, error(conn)} == {403, "forbidden"}
    end

    {_member, conn} = get(member, "/sso/providers", %{organization_id: "acme"})
    assert conn.status == 403

    # There's no domain to prove.
    for path <- tl(@manage) do
      {_admin, conn} = post(admin, path, %{provider_id: "acme"})
      assert conn.status == 400
      assert json(conn)["error"]["message"] =~ "no domain"
    end

    {_admin, conn} = post(admin, "/sso/delete-provider", %{provider_id: "acme"})
    assert json(conn) == %{"success" => true}
  end

  @tag auth: OwnersOnlyAuth
  test "without can_manage, no provider is for an organization", %{browser: browser} do
    {user, _user} = sign_up(browser)
    {user, conn} = register(user, "acme", %{organization_id: "acme"})
    assert conn.status == 403
    {user, conn} = get(user, "/sso/providers", %{organization_id: "acme"})
    assert conn.status == 403
    {_user, conn} = register(user, "mine")
    assert json(conn)["provider_id"] == "mine"
  end

  describe "OpenID Connect" do
    setup do
      stub()
    end

    defp stub(opts \\ []) do
      defaults = [
        public_routes: %{"/.well-known/openid-configuration" => @document},
        jwks_path: "/jwks"
      ]

      FakeProvider.stub(Auth, Keyword.merge(defaults, opts))
      :ok
    end

    defp start(params \\ %{}) do
      params = Map.merge(%{provider_id: "globex", error_callback_url: "/failed"}, params)
      {browser, conn} = post(Browser.new(Auth), "/sign-in/sso", params)
      {browser, json(conn)["url"] || flunk(inspect(json(conn)))}
    end

    defp callback(browser, params) do
      {browser, conn} = get(browser, "/sso/callback/globex", params)
      {_browser, session} = get(browser, "/get-session")
      assert json(session) == nil
      redirected_to(conn)
    end

    test "a sign-in has to name a provider, and stay on this site" do
      for params <- [%{}, %{email: "no-at-sign"}, %{email: "ada@elsewhere.example"}] do
        {_browser, conn} = post(Browser.new(Auth), "/sign-in/sso", params)
        assert {conn.status, error(conn)} == {404, "sso_provider_not_found"}
      end

      for key <- [:callback_url, :new_user_callback_url, :error_callback_url] do
        params = %{:provider_id => "globex", key => "https://evil.example/"}
        {_browser, conn} = post(Browser.new(Auth), "/sign-in/sso", params)
        assert conn.status in [400, 403]
        refute json(conn)["url"]
      end
    end

    test "an identity provider that's down" do
      stub(public_routes: %{"/.well-known/openid-configuration" => fn _conn -> {500, %{}} end})
      {_browser, conn} = post(Browser.new(Auth), "/sign-in/sso", %{provider_id: "globex"})
      assert {conn.status, error(conn)} == {502, "sso_provider_unavailable"}
    end

    test "callbacks without this browser's state" do
      {_browser, url} = start()
      # Another browser's, and none at all.
      assert callback(Browser.new(Auth), FakeProvider.approve(url)) =~ "/auth/error?error=state_"
      assert callback(Browser.new(Auth), %{code: "x"}) =~ "/auth/error?error=state_"
    end

    test "the provider refuses, or its answer isn't enough" do
      {browser, url} = start()
      state = FakeProvider.approve(url)["state"]
      refused = callback(browser, %{error: "access_denied", state: state})
      assert refused == "/failed?error=provider_error"

      # A code the provider doesn't know.
      {browser, url} = start()
      approved = %{FakeProvider.approve(url) | "code" => "stolen"}

      ExUnit.CaptureLog.capture_log(fn ->
        assert "/failed?error=" <> _ = callback(browser, approved)
      end)

      # OAuth alone doesn't say who signed in: the ID token must be there.
      {browser, url} = start()
      assert callback(browser, FakeProvider.approve(url)) == "/failed?error=invalid_id_token"
    end
  end
end
