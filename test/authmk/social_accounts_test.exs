defmodule Authmk.SocialAccountsTest do
  # What social sign-in keeps on the user and the account, and the token
  # answers, ID tokens and discovery documents it accepts.
  use Authmk.EmulationCase, async: true

  import Ecto.Query
  import ExUnit.CaptureLog

  alias Authmk.Test.{Browser, FakeProvider, Repo}

  defmodule Auth do
    use Authmk,
      otp_app: :authmk,
      repo: Authmk.Test.Repo,
      base_url: "http://localhost:4000",
      background: :inline,
      rate_limit: [enabled: false],
      plugins: [Authmk.Plugins.EmailPassword],
      social_providers: [
        acme: [
          provider: :generic,
          authorize_url: "https://acme.example/authorize",
          token_url: "https://acme.example/token",
          userinfo_url: "https://acme.example/me",
          client_id: "acme-id",
          client_secret: "client-secret",
          override_user_info_on_sign_in: true
        ],
        google: [client_id: "google-id", client_secret: "client-secret"],
        apple: [client_id: "apple-id", client_secret: "client-secret"],
        idp: [
          provider: :generic,
          issuer: "https://idp.example",
          client_id: "idp-id",
          client_secret: "client-secret"
        ]
      ],
      advanced: [http_options: [plug: {Req.Test, __MODULE__}]]
  end

  defmodule PlainAuth do
    # Tokens stored as they are.
    use Authmk,
      otp_app: :authmk,
      repo: Authmk.Test.Repo,
      base_url: "http://localhost:4000",
      background: :inline,
      rate_limit: [enabled: false],
      social_providers: [
        acme: [
          provider: :generic,
          authorize_url: "https://acme.example/authorize",
          token_url: "https://acme.example/token",
          userinfo_url: "https://acme.example/me",
          client_id: "acme-id",
          client_secret: "client-secret"
        ]
      ],
      account: [encrypt_oauth_tokens: false],
      advanced: [http_options: [plug: {Req.Test, Authmk.SocialAccountsTest.Auth}]]
  end

  defmodule NoIssuerAuth do
    use Authmk,
      otp_app: :authmk,
      repo: Authmk.Test.Repo,
      base_url: "http://localhost:4000",
      background: :inline,
      rate_limit: [enabled: false],
      social_providers: [
        idp: [
          provider: :generic,
          issuer: "https://idp.example",
          client_id: "idp-id",
          client_secret: "client-secret"
        ]
      ],
      advanced: [http_options: [plug: {Req.Test, Authmk.SocialAccountsTest.Auth}]]
  end

  defmodule UnknownProviderAuth do
    use Authmk,
      otp_app: :authmk,
      repo: Authmk.Test.Repo,
      base_url: "http://localhost:4000",
      social_providers: [myspace: [client_id: "id", client_secret: "secret"]]
  end

  @moduletag auth: Auth

  @profile %{
    "sub" => "u-1",
    "email" => "ada@example.com",
    "email_verified" => true,
    "name" => "Ada",
    "picture" => "https://acme.example/ada.png"
  }

  defp stub(profile \\ %{}, tokens \\ []),
    do: FakeProvider.stub(Auth, [routes: %{"/me" => Map.merge(@profile, profile)}] ++ tokens)

  defp approve(browser, path) do
    {browser, conn} = post(browser, path, %{provider: "acme", callback_url: "/done"})
    {browser, conn} = get(browser, "/callback/acme", FakeProvider.approve(json(conn)["url"]))
    {browser, redirected_to(conn)}
  end

  defp sign_in(browser), do: approve(browser, "/sign-in/social")
  defp link(browser), do: approve(browser, "/link-social")

  defp session_user(browser) do
    {_browser, conn} = get(browser, "/get-session")
    json(conn)["user"]
  end

  describe "signing in again" do
    test "takes the provider's new name and image when the app asks for it", %{browser: browser} do
      stub()
      {_browser, "/done"} = sign_in(browser)

      stub(%{"name" => "Ada Lovelace", "picture" => nil})
      {browser, "/done"} = sign_in(browser)

      user = session_user(browser)
      assert user["name"] == "Ada Lovelace"
      # The provider sent no image: the old one stays.
      assert user["image"] == "https://acme.example/ada.png"
    end

    test "marks the email verified once the provider verified it", %{browser: browser} do
      stub(%{"email_verified" => false})
      {browser, "/done"} = sign_in(browser)
      assert session_user(browser)["email_verified"] == false

      # Another address the provider verified proves nothing about this one.
      stub(%{"email" => "other@example.com"})
      {browser, "/done"} = sign_in(browser)
      assert session_user(browser)["email_verified"] == false

      stub()
      {browser, "/done"} = sign_in(browser)
      assert session_user(browser)["email_verified"] == true
    end

    test "a profile with an empty id is refused", %{browser: browser} do
      stub(%{"sub" => ""})
      {_browser, location} = sign_in(browser)

      assert location =~ "error=unable_to_get_user_info"
      assert Repo.aggregate("users", :count) == 0
    end
  end

  describe "linking" do
    test "an account linked already gets the new tokens, and stays one", %{browser: browser} do
      {browser, _user} = sign_up(browser)
      stub(%{}, access_token: "first", scope: "read")
      {browser, "/done"} = link(browser)

      stub(%{}, access_token: "second", scope: "read write")
      {browser, "/done"} = link(browser)

      {browser, conn} = post(browser, "/get-access-token", %{provider_id: "acme"})
      assert %{"access_token" => "second", "scopes" => ["read", "write"]} = json(conn)

      {_browser, conn} = get(browser, "/list-accounts")
      assert Enum.count(json(conn), &(&1["provider_id"] == "acme")) == 1
    end

    test "another user's account can't be linked", %{browser: browser} do
      stub()
      {_owner, "/done"} = sign_in(browser)

      {thief, _user} = sign_up(Browser.new(Auth), %{email: "eve@example.com"})
      {thief, location} = link(thief)
      assert location =~ "error=account_already_linked_to_different_user"

      {_thief, conn} = get(thief, "/list-accounts")
      assert Enum.map(json(conn), & &1["provider_id"]) == ["credential"]
      assert Repo.aggregate(from(a in "accounts", where: a.provider_id == "acme"), :count) == 1
    end
  end

  describe "stored tokens" do
    defp access_token(browser) do
      {_browser, conn} = post(browser, "/get-access-token", %{provider_id: "acme"})
      json(conn)
    end

    test "lifetimes and scopes come in every shape providers send", %{browser: browser} do
      stub(%{}, expires_in: "3600", scope: ["read", "write"])
      {browser, "/done"} = sign_in(browser)

      body = access_token(browser)
      {:ok, expires_at, 0} = DateTime.from_iso8601(body["access_token_expires_at"])
      assert_in_delta DateTime.diff(expires_at, DateTime.utc_now()), 3600, 60
      assert body["scopes"] == ["read", "write"]
    end

    test "a lifetime that isn't a number is no lifetime", %{browser: browser} do
      stub(%{}, expires_in: "soon")
      {browser, "/done"} = sign_in(browser)

      assert access_token(browser)["access_token_expires_at"] == nil
    end

    test "an encrypted token that was tampered with isn't handed out", %{browser: browser} do
      stub(%{}, access_token: "secret-token")
      {browser, "/done"} = sign_in(browser)
      assert access_token(browser)["access_token"] == "secret-token"

      Repo.update_all(from(a in "accounts"), set: [access_token: "enc:tampered"])
      assert access_token(browser)["access_token"] == nil
    end

    @tag auth: PlainAuth
    test "without encryption, tokens are stored and read as they are", %{browser: browser} do
      stub(%{}, access_token: "plain-token")
      {browser, "/done"} = sign_in(browser)

      assert Repo.all(from(a in "accounts", select: a.access_token)) == ["plain-token"]
      assert access_token(browser)["access_token"] == "plain-token"
    end
  end

  describe "ID tokens from clients" do
    setup do
      {jwk, jwks} = FakeProvider.signing_key()
      FakeProvider.stub(Auth, jwks: jwks)
      %{jwk: jwk, jwks: jwks}
    end

    defp claims(overrides) do
      now = System.system_time(:second)

      Map.merge(
        %{
          "iss" => "https://accounts.google.com",
          "aud" => "google-id",
          "sub" => "g-1",
          "email" => "ada@example.com",
          "email_verified" => true,
          "iat" => now,
          "exp" => now + 600,
          "nonce" => "n-1"
        },
        overrides
      )
    end

    defp sign_in_with(browser, token, provider \\ "google") do
      {_browser, conn} =
        post(browser, "/sign-in/social", %{
          provider: provider,
          id_token: %{token: token, nonce: "n-1"}
        })

      json(conn)
    end

    defp refused?(body), do: body["error"]["code"] == "invalid_id_token"

    test "garbage is refused", %{browser: browser} do
      for token <- ["", "garbage", "a.b.c", "eyJhbGciOiJSUzI1NiJ9"] do
        assert refused?(sign_in_with(browser, token)), token
      end

      assert Repo.aggregate("users", :count) == 0
    end

    test "a missing nonce, or one that isn't text, is refused", %{browser: browser, jwk: jwk} do
      for nonce <- [nil, 1, ["n-1"]] do
        token = FakeProvider.id_token(jwk, claims(%{"nonce" => nonce}))
        assert refused?(sign_in_with(browser, token)), inspect(nonce)
      end
    end

    test "a token without a key id is checked with the provider's first key", %{
      browser: browser,
      jwk: jwk
    } do
      {other, _jwks} = FakeProvider.signing_key()
      header = %{"alg" => "RS256"}

      forged = FakeProvider.id_token(other, claims(%{}), header)
      assert refused?(sign_in_with(browser, forged))

      token = FakeProvider.id_token(jwk, claims(%{}), header)
      assert sign_in_with(browser, token)["user"]["email"] == "ada@example.com"
    end

    test "a provider key that can't be read verifies nothing", %{
      browser: browser,
      jwk: jwk,
      jwks: %{"keys" => [key]}
    } do
      FakeProvider.stub(Auth, jwks: %{"keys" => [Map.delete(key, "n")]})
      assert refused?(sign_in_with(browser, FakeProvider.id_token(jwk, claims(%{}))))
    end

    # Apple's tokens count for an hour after they were issued.
    test "with a maximum age, a token must say when it was issued", %{
      browser: browser,
      jwk: jwk,
      jwks: jwks
    } do
      FakeProvider.stub(Auth, jwks: jwks, jwks_path: "/auth/keys")
      apple = claims(%{"iss" => "https://appleid.apple.com", "aud" => "apple-id"})

      token = FakeProvider.id_token(jwk, Map.delete(apple, "iat"))
      assert refused?(sign_in_with(browser, token, "apple"))

      token = FakeProvider.id_token(jwk, %{apple | "iat" => apple["iat"] - 7200})
      assert refused?(sign_in_with(browser, token, "apple"))

      token = FakeProvider.id_token(jwk, apple)
      assert sign_in_with(browser, token, "apple")["user"]["email"] == "ada@example.com"
    end
  end

  describe "discovery" do
    @document %{
      "issuer" => "https://idp.example",
      "authorization_endpoint" => "https://idp.example/authorize",
      "token_endpoint" => "https://idp.example/token"
    }

    defp start_idp(browser, answer) do
      FakeProvider.stub(Auth,
        public_routes: %{"/.well-known/openid-configuration" => fn _conn -> answer end}
      )

      {{_browser, conn}, _log} =
        with_log(fn -> post(browser, "/sign-in/social", %{provider: "idp"}) end)

      json(conn)
    end

    test "a failed answer isn't kept: the next sign-in asks again", %{browser: browser} do
      assert start_idp(browser, {503, %{}})["error"]["code"] == "discovery_failed"

      without_endpoints = {200, %{"issuer" => "https://idp.example"}}
      assert start_idp(browser, without_endpoints)["error"]["code"] == "discovery_failed"

      assert start_idp(browser, {200, @document})["url"] =~ "https://idp.example/authorize?"
    end
  end

  @tag auth: NoIssuerAuth
  test "a discovery document must name its issuer", %{browser: browser} do
    body = start_idp(browser, {200, Map.delete(@document, "issuer")})
    assert body["error"]["code"] == "discovery_failed"
  end

  test "an unknown provider name fails at startup, naming the built-in ones" do
    assert {:error, {{%ArgumentError{message: message}, _stack}, _child}} =
             start_supervised(UnknownProviderAuth)

    assert message =~ "unknown social provider :myspace"
    assert message =~ ":github"
    assert message =~ "provider: YourModule"
  end
end
