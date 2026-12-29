defmodule Authmk.RuntimeProvidersTest do
  # Social providers from `social_provider_for`: found by name per request,
  # and trusted less than those in the config.
  use Authmk.EmulationCase, async: true

  import Ecto.Query

  alias Authmk.Test.{Browser, FakeProvider, Repo}

  defmodule Auth do
    use Authmk,
      otp_app: :authmk,
      repo: Authmk.Test.Repo,
      base_url: "http://localhost:4000",
      background: :inline,
      rate_limit: [enabled: false],
      social_providers: [
        fixed: [
          provider: :generic,
          authorize_url: "https://fixed.example/authorize",
          token_url: "https://fixed.example/token",
          userinfo_url: "https://fixed.example/me",
          client_id: "fixed-id",
          client_secret: "client-secret"
        ]
      ],
      account: [social_provider_for: &__MODULE__.provider/2],
      plugins: [Authmk.Plugins.EmailPassword],
      advanced: [http_options: [plug: {Req.Test, __MODULE__}]]

    def provider("idp-7f3a", %Authmk.Context{}), do: options("https://corp.example")
    def provider("idp-trusted", _ctx), do: [trust_email: true] ++ options("https://corp.example")
    def provider("idp-internal", _ctx), do: options("http://10.0.0.5")
    # Never reached: the config's own wins.
    def provider("fixed", _ctx), do: options("https://evil.example")
    def provider(_name, _ctx), do: nil

    defp options(origin) do
      [
        provider: :generic,
        authorize_url: origin <> "/authorize",
        token_url: origin <> "/token",
        userinfo_url: origin <> "/me",
        client_id: "corp-id",
        client_secret: "client-secret"
      ]
    end
  end

  @moduletag auth: Auth

  setup do
    FakeProvider.stub(Auth,
      routes: %{
        "/me" => %{
          "sub" => "u-1",
          "email" => "ada@example.com",
          "email_verified" => true,
          "name" => "Ada"
        }
      }
    )
  end

  defp start(browser, provider) do
    {browser, conn} =
      post(browser, "/sign-in/social", %{provider: provider, callback_url: "/done"})

    {browser, json(conn)}
  end

  defp sign_in(browser, provider) do
    {browser, %{"url" => url}} = start(browser, provider)
    {_browser, conn} = get(browser, "/callback/#{provider}", FakeProvider.approve(url))
    redirected_to(conn)
  end

  defp verify_local_user do
    {_browser, _user} = sign_up(Browser.new(Auth))
    Repo.update_all(Auth.User, set: [email_verified: true])
  end

  test "signs up and in with a provider found by name", %{browser: browser} do
    assert sign_in(browser, "idp-7f3a") == "/done"
    assert sign_in(Browser.new(Auth), "idp-7f3a") == "/done"
    assert Repo.all(from(a in "accounts", select: a.provider_id)) == ["idp-7f3a"]
    # Its word on the email isn't taken.
    assert Repo.all(from(u in "users", select: u.email_verified)) in [[false], [0]]
  end

  test "names it doesn't know, and names in the config", %{browser: browser} do
    {browser, body} = start(browser, "nobody")
    assert body["error"]["code"] == "oauth_provider_not_found"

    {_browser, %{"url" => url}} = start(browser, "fixed")
    assert url =~ "https://fixed.example/authorize"
  end

  test "can't take over a user by claiming their email", %{browser: browser} do
    verify_local_user()
    assert sign_in(browser, "idp-7f3a") =~ "error=account_not_linked"
    assert sign_in(Browser.new(Auth), "idp-trusted") == "/done"
  end

  test "isn't called at a private address", %{browser: browser} do
    assert sign_in(browser, "idp-internal") =~ "error=invalid_code"
  end
end
