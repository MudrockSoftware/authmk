defmodule Authmk.OAuthProviderTenantsTest do
  use Authmk.EmulationCase, async: true

  alias Authmk.Plugins.{JWT, OAuthProvider}
  alias Authmk.Test.Browser

  @base "http://localhost:4000"

  defmodule Auth do
    use Authmk,
      otp_app: :authmk,
      repo: Authmk.Test.Repo,
      base_url: "http://localhost:4000",
      background: :inline,
      rate_limit: [enabled: false],
      advanced: [http_options: [plug: {Req.Test, __MODULE__}]],
      tenant: &__MODULE__.tenant/1,
      plugins: [
        Authmk.Plugins.EmailPassword,
        {Authmk.Plugins.JWT, algorithm: "ES256", extra_algorithms: ["RS256"], tenants: true},
        {Authmk.Plugins.OAuthProvider,
         tenants: true,
         jwt_access_tokens: true,
         issuer: &__MODULE__.issuer/1,
         endpoint_url: &__MODULE__.endpoint_url/2,
         login_page: &__MODULE__.login_page/1,
         consent_page: "/consent",
         scopes: ["openid", "profile", "email", "offline_access", "read"],
         resources: ["https://api.example.com"],
         access_token_claims: &__MODULE__.access_token_claims/1,
         claims: &__MODULE__.claims/1,
         client_options: &__MODULE__.client_options/2}
      ]

    # The app's router puts the realm from the path here (see Realms below).
    def tenant(conn), do: conn.private[:realm]

    def issuer(%{tenant: nil}), do: "http://localhost:4000/auth"
    def issuer(%{tenant: realm}), do: "http://localhost:4000/realms/" <> realm

    @paths %{
      oauth2_authorize: "/auth",
      oauth2_token: "/token",
      oauth2_userinfo: "/userinfo",
      oauth2_introspect: "/token/introspect",
      oauth2_revoke: "/revoke",
      oauth2_end_session: "/logout",
      jwks: "/certs"
    }

    def endpoint_url(_endpoint, %{tenant: nil}), do: nil

    def endpoint_url(endpoint, ctx) do
      if path = @paths[endpoint], do: issuer(ctx) <> "/protocol/openid-connect" <> path
    end

    def login_page(%{tenant: nil}), do: "/sign-in"
    def login_page(%{tenant: realm}), do: "/realms/" <> realm <> "/login"

    def access_token_claims(%{client: client, user: user}) do
      %{
        "realm_access" => %{"roles" => if(user, do: ["user"], else: ["service"])},
        "aud" => ["account", client.client_id],
        "iss" => "forged",
        "scope" => "everything"
      }
    end

    # ID tokens and user info apart: the ID token says what it is.
    def claims(%{target: :id_token}), do: %{"typ" => "ID", "target" => "id_token"}
    def claims(%{target: :userinfo}), do: %{"target" => "userinfo"}

    def client_options(%{name: "service app"}, _ctx),
      do: [client_credentials_subject: "service-account-1"]

    def client_options(%{name: "rs256 app"}, _ctx),
      do: [signing_algorithm: "RS256", access_token_expires_in: 120]

    def client_options(%{name: "par app"}, _ctx),
      do: [require_pushed_authorization_requests: true]

    def client_options(_client, _ctx), do: []
  end

  # The app's router: realm paths rewritten to authmk's, with the realm
  # for the `tenant` function; `/realms/:realm/authmk/...` reaches any of
  # authmk's endpoints in the realm (the sign-in page's `/oauth2/continue`).
  # Anything else goes to authmk as it is.
  defmodule Realms do
    @behaviour Plug

    @routes %{
      ["auth"] => ["oauth2", "authorize"],
      ["token"] => ["oauth2", "token"],
      ["userinfo"] => ["oauth2", "userinfo"],
      ["token", "introspect"] => ["oauth2", "introspect"],
      ["revoke"] => ["oauth2", "revoke"],
      ["logout"] => ["oauth2", "end-session"],
      ["certs"] => ["jwks"],
      ["par"] => ["oauth2", "par"]
    }

    @impl true
    def init(opts), do: opts

    @impl true
    def call(%Plug.Conn{path_info: ["realms", realm | rest]} = conn, _opts) do
      path =
        case rest do
          [".well-known", document] -> [".well-known", document]
          ["authmk" | path] -> path
          ["protocol", "openid-connect" | endpoint] -> Map.fetch!(@routes, endpoint)
        end

      conn
      |> Plug.Conn.put_private(:realm, realm)
      |> Map.put(:path_info, path)
      |> Auth.call([])
    end

    def call(conn, _opts), do: Auth.call(conn, [])
  end

  @moduletag auth: Auth

  @redirect_uri "https://client.example/callback"

  defp realm(realm), do: "/realms/" <> realm
  defp oidc(realm, path), do: realm(realm) <> "/protocol/openid-connect" <> path

  defp create_client(realm, metadata, opts \\ []) do
    metadata =
      Map.merge(
        %{
          "redirect_uris" => [@redirect_uri],
          "grant_types" => ["authorization_code", "refresh_token", "client_credentials"],
          "scope" => "openid profile email offline_access read"
        },
        metadata
      )

    OAuthProvider.create_client(Auth, metadata, Keyword.put(opts, :tenant, realm))
  end

  defp server(client) do
    credentials = Base.encode64(client.client_id <> ":" <> client.client_secret)
    %{Browser.new(Realms) | headers: [{"authorization", "Basic " <> credentials}], origin: nil}
  end

  defp client_credentials(realm, client) do
    {_server, conn} =
      post(server(client), oidc(realm, "/token"), %{grant_type: "client_credentials"})

    conn
  end

  defp jwks(realm) do
    {_browser, conn} = get(Browser.new(Realms), oidc(realm, "/certs"))
    json(conn)["keys"]
  end

  defp verify(keys, token) do
    kid = JOSE.JWS.peek_protected(token) |> JSON.decode!() |> Map.fetch!("kid")

    case Enum.find(keys, &(&1["kid"] == kid)) do
      nil ->
        :error

      key ->
        {true, %JOSE.JWT{fields: claims}, _jws} =
          JOSE.JWT.verify_strict(JOSE.JWK.from_map(key), [key["alg"]], token)

        {:ok, claims}
    end
  end

  defp query(url), do: URI.decode_query(URI.parse(url).query || "")

  defp pkce do
    verifier = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
    {verifier, :sha256 |> :crypto.hash(verifier) |> Base.url_encode64(padding: false)}
  end

  test "each tenant has its own discovery document" do
    {_browser, conn} =
      get(Browser.new(Realms), realm("acme") <> "/.well-known/openid-configuration")

    document = json(conn)

    assert document["issuer"] == @base <> "/realms/acme"
    assert document["authorization_endpoint"] == @base <> oidc("acme", "/auth")
    assert document["token_endpoint"] == @base <> oidc("acme", "/token")
    assert document["userinfo_endpoint"] == @base <> oidc("acme", "/userinfo")
    assert document["introspection_endpoint"] == @base <> oidc("acme", "/token/introspect")
    assert document["end_session_endpoint"] == @base <> oidc("acme", "/logout")
    assert document["jwks_uri"] == @base <> oidc("acme", "/certs")
    assert document["id_token_signing_alg_values_supported"] == ["ES256", "RS256"]

    # authmk's own URL where the app doesn't give one.
    assert document["pushed_authorization_request_endpoint"] == @base <> "/auth/oauth2/par"

    {_browser, conn} =
      get(Browser.new(Realms), realm("globex") <> "/.well-known/openid-configuration")

    assert json(conn)["issuer"] == @base <> "/realms/globex"

    {_browser, conn} = get(Browser.new(Realms), "/.well-known/openid-configuration")
    assert json(conn)["issuer"] == @base <> "/auth"
    assert json(conn)["token_endpoint"] == @base <> "/auth/oauth2/token"
  end

  test "a client_id is unique per tenant, and a client works only in its own" do
    {:ok, acme} = create_client("acme", %{}, client_id: "grafana-app")
    {:ok, globex} = create_client("globex", %{}, client_id: "grafana-app")
    assert acme.client_id == globex.client_id

    assert {:error, %Authmk.Error{code: :invalid_client_metadata}} =
             create_client("acme", %{}, client_id: "grafana-app")

    assert client_credentials("acme", acme).status == 200
    assert client_credentials("globex", globex).status == 200

    # The same client_id with the other tenant's secret.
    assert client_credentials("acme", globex).status == 401
    assert client_credentials("globex", acme).status == 401

    # Not without a tenant either.
    {_server, conn} = post(server(acme), "/oauth2/token", %{grant_type: "client_credentials"})
    assert conn.status == 401

    assert OAuthProvider.public_client(Auth, "grafana-app", tenant: "acme")
    refute OAuthProvider.public_client(Auth, "grafana-app")
    refute OAuthProvider.public_client(Auth, "grafana-app", tenant: "initech")
  end

  test "access tokens are JWTs signed with the tenant's own keys" do
    {:ok, acme} = create_client("acme", %{})
    {:ok, globex} = create_client("globex", %{})

    acme_token = json(client_credentials("acme", acme))["access_token"]
    globex_token = json(client_credentials("globex", globex))["access_token"]

    acme_keys = jwks("acme")
    globex_keys = jwks("globex")
    assert [%{"alg" => "ES256"}] = acme_keys
    assert [%{"alg" => "ES256"}] = globex_keys
    assert hd(acme_keys)["kid"] != hd(globex_keys)["kid"]

    assert {:ok, claims} = verify(acme_keys, acme_token)
    assert :error = verify(globex_keys, acme_token)
    assert :error = verify(acme_keys, globex_token)

    # The app's claims, but never over the protocol's.
    assert claims["iss"] == @base <> "/realms/acme"
    assert claims["scope"] == "profile email read"
    assert claims["client_id"] == acme.client_id
    assert claims["sub"] == acme.client_id
    assert claims["aud"] == ["account", acme.client_id]
    assert claims["realm_access"] == %{"roles" => ["service"]}

    # No keys outside a tenant were made.
    {_browser, conn} = get(Browser.new(Realms), "/jwks")
    assert json(conn)["keys"] == []
  end

  test "tokens only work in their own tenant" do
    {:ok, acme} = create_client("acme", %{})
    {:ok, globex} = create_client("globex", %{})
    token = json(client_credentials("acme", acme))["access_token"]

    introspect = fn realm, client ->
      {_server, conn} = post(server(client), oidc(realm, "/token/introspect"), %{token: token})
      json(conn)
    end

    assert %{"active" => true, "iss" => iss} = introspect.("acme", acme)
    assert iss == @base <> "/realms/acme"
    assert introspect.("globex", globex) == %{"active" => false}

    assert {:ok, _access} = OAuthProvider.verify_access_token(Auth, token, tenant: "acme")
    assert {:error, _invalid} = OAuthProvider.verify_access_token(Auth, token, tenant: "globex")
    assert {:error, _invalid} = OAuthProvider.verify_access_token(Auth, token)

    # Revoking from another tenant does nothing.
    {_server, conn} = post(server(globex), oidc("globex", "/revoke"), %{token: token})
    assert conn.status == 200
    assert {:ok, _access} = OAuthProvider.verify_access_token(Auth, token, tenant: "acme")
  end

  test "sign in to a tenant's client, with its pages, issuer and keys", %{browser: browser} do
    {:ok, client} = create_client("acme", %{}, skip_consent: true)
    {verifier, challenge} = pkce()
    browser = %{browser | auth: Realms}

    params = %{
      response_type: "code",
      client_id: client.client_id,
      redirect_uri: @redirect_uri,
      scope: "openid email offline_access",
      nonce: "n-1",
      code_challenge: challenge,
      code_challenge_method: "S256"
    }

    {browser, conn} = get(browser, oidc("acme", "/auth"), params)
    login = redirected_to(conn)
    assert String.starts_with?(login, @base <> "/realms/acme/login?")

    {browser, _user} = sign_up(browser)
    oauth_query = query(login)["oauth_query"]

    # The request goes on only in its own tenant.
    {_browser, conn} = post(browser, "/oauth2/continue", %{oauth_query: oauth_query})
    assert json(conn)["error"]["code"] == "invalid_oauth_query"

    {_browser, conn} =
      post(browser, realm("globex") <> "/authmk/oauth2/continue", %{oauth_query: oauth_query})

    assert json(conn)["error"]["code"] == "invalid_oauth_query"

    {_browser, conn} =
      post(browser, realm("acme") <> "/authmk/oauth2/continue", %{oauth_query: oauth_query})

    back = json(conn)["url"]
    assert query(back)["iss"] == @base <> "/realms/acme"

    {_server, conn} =
      post(server(client), oidc("acme", "/token"), %{
        grant_type: "authorization_code",
        code: query(back)["code"],
        redirect_uri: @redirect_uri,
        code_verifier: verifier
      })

    tokens = json(conn)
    assert {:ok, id_claims} = verify(jwks("acme"), tokens["id_token"])
    assert id_claims["iss"] == @base <> "/realms/acme"
    assert id_claims["aud"] == client.client_id
    assert id_claims["typ"] == "ID"
    assert id_claims["target"] == "id_token"

    assert {:ok, access_claims} = verify(jwks("acme"), tokens["access_token"])
    assert access_claims["realm_access"] == %{"roles" => ["user"]}
    assert access_claims["azp"] == client.client_id
    assert is_integer(access_claims["auth_time"])

    {_browser, conn} =
      get(
        %{
          Browser.new(Realms)
          | headers: [{"authorization", "Bearer " <> tokens["access_token"]}]
        },
        oidc("acme", "/userinfo")
      )

    assert json(conn)["email"] == "ada@example.com"
    assert json(conn)["target"] == "userinfo"
    refute Map.has_key?(json(conn), "typ")

    {_browser, conn} =
      get(
        %{
          Browser.new(Realms)
          | headers: [{"authorization", "Bearer " <> tokens["access_token"]}]
        },
        oidc("globex", "/userinfo")
      )

    assert conn.status == 401

    # The refresh token too.
    {:ok, globex} = create_client("globex", %{}, client_id: client.client_id)

    {_server, conn} =
      post(server(globex), oidc("globex", "/token"), %{
        grant_type: "refresh_token",
        refresh_token: tokens["refresh_token"]
      })

    assert json(conn)["error"] == "invalid_grant"
  end

  test "a resource's token keeps the resource as its audience" do
    {:ok, client} = create_client("acme", %{})

    {_server, conn} =
      post(server(client), oidc("acme", "/token"), %{
        grant_type: "client_credentials",
        resource: "https://api.example.com"
      })

    assert {:ok, claims} = verify(jwks("acme"), json(conn)["access_token"])
    assert claims["aud"] == "https://api.example.com"
    assert claims["realm_access"] == %{"roles" => ["service"]}
  end

  test "back-channel logout comes from the client's tenant", %{browser: browser} do
    test = self()

    Req.Test.stub(Auth, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(test, {:logout_token, URI.decode_query(body)["logout_token"]})
      Plug.Conn.send_resp(conn, 200, "")
    end)

    {:ok, client} =
      create_client(
        "acme",
        %{"backchannel_logout_uri" => "https://client.example/logout", "scope" => "openid"},
        skip_consent: true
      )

    {verifier, challenge} = pkce()
    {browser, _user} = sign_up(%{browser | auth: Realms})

    {browser, conn} =
      get(browser, oidc("acme", "/auth"), %{
        response_type: "code",
        client_id: client.client_id,
        redirect_uri: @redirect_uri,
        scope: "openid",
        code_challenge: challenge,
        code_challenge_method: "S256"
      })

    {_server, _conn} =
      post(server(client), oidc("acme", "/token"), %{
        grant_type: "authorization_code",
        code: query(redirected_to(conn))["code"],
        redirect_uri: @redirect_uri,
        code_verifier: verifier
      })

    # Signing out outside any tenant.
    {_browser, _conn} = post(browser, "/sign-out")

    assert_received {:logout_token, token}
    assert {:ok, claims} = verify(jwks("acme"), token)
    assert claims["iss"] == @base <> "/realms/acme"
    assert claims["aud"] == client.client_id
  end

  test "client options: lifetimes and signing algorithm per client" do
    {:ok, rs256} = create_client("acme", %{"client_name" => "rs256 app"})
    {:ok, default} = create_client("acme", %{"client_name" => "other app"})

    rs256_tokens = json(client_credentials("acme", rs256))
    default_tokens = json(client_credentials("acme", default))

    assert rs256_tokens["expires_in"] == 120
    assert default_tokens["expires_in"] == 3600

    assert %{"alg" => "RS256"} =
             rs256_tokens["access_token"] |> JOSE.JWS.peek_protected() |> JSON.decode!()

    assert %{"alg" => "ES256"} =
             default_tokens["access_token"] |> JOSE.JWS.peek_protected() |> JSON.decode!()

    keys = jwks("acme")
    assert keys |> Enum.map(& &1["alg"]) |> Enum.sort() == ["ES256", "RS256"]
    assert {:ok, %{"exp" => exp, "iat" => iat}} = verify(keys, rs256_tokens["access_token"])
    assert exp - iat == 120
  end

  test "client options: a service account as the subject of client credentials tokens" do
    {:ok, service} = create_client("acme", %{"client_name" => "service app"})
    {:ok, other} = create_client("acme", %{"client_name" => "other app"})

    token = json(client_credentials("acme", service))["access_token"]
    assert {:ok, claims} = verify(jwks("acme"), token)
    assert claims["sub"] == "service-account-1"
    assert claims["azp"] == service.client_id

    {_server, conn} = post(server(service), oidc("acme", "/token/introspect"), %{token: token})
    assert json(conn)["sub"] == "service-account-1"

    other_token = json(client_credentials("acme", other))["access_token"]
    assert {:ok, %{"sub" => sub}} = verify(jwks("acme"), other_token)
    assert sub == other.client_id
  end

  test "client options: pushed requests required for one client" do
    {:ok, par} = create_client("acme", %{"client_name" => "par app"})
    {:ok, other} = create_client("acme", %{"client_name" => "other app"})
    {_verifier, challenge} = pkce()

    authorize = fn client ->
      {_browser, conn} =
        get(Browser.new(Realms), oidc("acme", "/auth"), %{
          response_type: "code",
          client_id: client.client_id,
          redirect_uri: @redirect_uri,
          scope: "openid",
          code_challenge: challenge,
          code_challenge_method: "S256"
        })

      redirected_to(conn)
    end

    assert query(authorize.(par))["error"] == "invalid_request"
    assert authorize.(other) =~ "/realms/acme/login?"
  end

  test "DPoP proofs are for the app's URL of the endpoint" do
    {:ok, client} = create_client("acme", %{})
    jwk = JOSE.JWK.generate_key({:ec, "P-256"})

    proof = fn url ->
      {_kty, public} = jwk |> JOSE.JWK.to_public() |> JOSE.JWK.to_map()

      claims = %{
        "htm" => "POST",
        "htu" => url,
        "iat" => System.system_time(:second),
        "jti" => Base.encode16(:crypto.strong_rand_bytes(8))
      }

      header = %{"alg" => "ES256", "typ" => "dpop+jwt", "jwk" => public}
      {_alg, token} = jwk |> JOSE.JWT.sign(header, claims) |> JOSE.JWS.compact()
      token
    end

    request = fn url ->
      server = server(client)
      server = %{server | headers: [{"dpop", proof.(url)} | server.headers]}
      {_server, conn} = post(server, oidc("acme", "/token"), %{grant_type: "client_credentials"})
      json(conn)
    end

    assert %{"token_type" => "DPoP"} = request.(@base <> oidc("acme", "/token"))
    assert %{"error" => "invalid_dpop_proof"} = request.(@base <> "/auth/oauth2/token")
  end

  test "the JWT plugin's own tokens check against the tenant's keys" do
    {:ok, client} = create_client("acme", %{})
    _token = json(client_credentials("acme", client))["access_token"]

    ctx = %{Authmk.Context.new(Auth.config()) | base_url: @base, tenant: "acme"}

    {:ok, token} =
      JWT.sign_claims(ctx, %{
        "iss" => @base,
        "aud" => @base,
        "exp" => System.system_time(:second) + 60
      })

    assert {:ok, _claims} = JWT.verify(Auth, token, tenant: "acme")
    assert {:error, _invalid} = JWT.verify(Auth, token, tenant: "globex")
    assert {:error, _invalid} = JWT.verify(Auth, token)

    assert_raise ArgumentError, fn -> JWT.sign_claims(ctx, %{}, %{}, "PS512") end
  end

  test "tenants needs keys per tenant, and refuses options it can't keep apart" do
    jwt = {JWT, JWT.init([])}
    tenant_jwt = {JWT, JWT.init(tenants: true)}
    provider = [login_page: "/sign-in", consent_page: "/consent", tenants: true]

    assert_raise ArgumentError, ~r/JWT with tenants/, fn ->
      OAuthProvider.check_plugins(OAuthProvider.init(provider), [jwt])
    end

    assert :ok = OAuthProvider.check_plugins(OAuthProvider.init(provider), [tenant_jwt])

    assert_raise ArgumentError, ~r/DeviceAuthorization/, fn ->
      OAuthProvider.check_plugins(OAuthProvider.init(provider), [
        tenant_jwt,
        {Authmk.Plugins.DeviceAuthorization, []}
      ])
    end

    assert_raise ArgumentError, ~r/client_reference/, fn ->
      OAuthProvider.init(provider ++ [client_reference: fn _ctx -> nil end])
    end

    assert_raise ArgumentError, ~r/extra_algorithms/, fn ->
      JWT.init(extra_algorithms: ["RS256"], sign: fn _claims, _ctx -> "" end)
    end
  end
end
