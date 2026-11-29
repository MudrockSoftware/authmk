defmodule Authmk.OAuthProviderRevocationTest do
  # Refresh tokens end with the sessions they came from, revoked chains stay
  # revoked, and users who can't sign in any more get no new tokens.
  use Authmk.EmulationCase, async: true

  import Ecto.Query

  alias Authmk.Plugins.{OAuthProvider, SCIM}
  alias Authmk.Test.{Browser, Repo}

  defmodule Auth do
    use Authmk,
      otp_app: :authmk,
      repo: Authmk.Test.Repo,
      base_url: "http://localhost:4000",
      background: :inline,
      rate_limit: [enabled: false],
      plugins: [
        Authmk.Plugins.EmailPassword,
        Authmk.Plugins.JWT,
        Authmk.Plugins.Admin,
        Authmk.Plugins.Organization,
        Authmk.Plugins.SCIM,
        {Authmk.Plugins.OAuthProvider,
         login_page: "/sign-in", consent_page: "/consent", scopes: ["openid", "offline_access"]}
      ]
  end

  @moduletag auth: Auth

  @redirect_uri "https://client.example/cb"

  setup do
    {:ok, client} =
      OAuthProvider.create_client(
        Auth,
        %{
          "redirect_uris" => [@redirect_uri],
          "grant_types" => ["authorization_code", "refresh_token"],
          "scope" => "openid offline_access"
        },
        skip_consent: true
      )

    %{client: client}
  end

  # The client's server, calling the token endpoint with its secret.
  defp client_server(client) do
    credentials = Base.encode64(client.client_id <> ":" <> client.client_secret)
    %{Browser.new(Auth) | origin: nil, headers: [{"authorization", "Basic " <> credentials}]}
  end

  defp token(client, params) do
    {_server, conn} = post(client_server(client), "/oauth2/token", params)
    json(conn)
  end

  defp refresh(client, refresh_token),
    do: token(client, %{grant_type: "refresh_token", refresh_token: refresh_token})

  # A signed-in browser goes through the client's sign-in; returns the tokens.
  defp tokens_for(browser, client) do
    verifier = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
    challenge = :sha256 |> :crypto.hash(verifier) |> Base.url_encode64(padding: false)

    {_browser, conn} =
      get(browser, "/oauth2/authorize", %{
        response_type: "code",
        client_id: client.client_id,
        redirect_uri: @redirect_uri,
        scope: "openid offline_access",
        code_challenge: challenge,
        code_challenge_method: "S256"
      })

    code = URI.decode_query(URI.parse(redirected_to(conn)).query)["code"]

    tokens =
      token(client, %{
        grant_type: "authorization_code",
        code: code,
        redirect_uri: @redirect_uri,
        code_verifier: verifier
      })

    assert %{"refresh_token" => _, "access_token" => _} = tokens
    tokens
  end

  defp active?(client, token) do
    {_server, conn} = post(client_server(client), "/oauth2/introspect", %{token: token})
    json(conn)["active"]
  end

  # The session outlives nothing: expired, it can't be found to end.
  defp expire_sessions do
    Repo.update_all("sessions", set: [expires_at: DateTime.add(DateTime.utc_now(), -60)])
  end

  # https://github.com/MudrockSoftware/authmk/issues/1
  test "signing out ends the refresh tokens the session gave out", %{
    browser: browser,
    client: client
  } do
    {browser, _user} = sign_up(browser)
    tokens = tokens_for(browser, client)
    rotated = refresh(client, tokens["refresh_token"])
    assert rotated["access_token"]

    {_browser, conn} = post(browser, "/sign-out")
    assert conn.status == 200

    # The whole chain, used tokens and the current one alike.
    for refresh_token <- [tokens["refresh_token"], rotated["refresh_token"]] do
      assert refresh(client, refresh_token)["error"] == "invalid_grant"
      refute active?(client, refresh_token)
    end

    refute active?(client, rotated["access_token"])
  end

  # https://github.com/MudrockSoftware/authmk/issues/1
  test "signing out everywhere ends every session's refresh tokens", %{
    browser: browser,
    client: client
  } do
    {browser, _user} = sign_up(browser)
    {other_device, _conn} = post(Browser.new(Auth), "/sign-in/email", credentials())
    first = tokens_for(browser, client)
    second = tokens_for(other_device, client)

    {_browser, conn} = post(browser, "/revoke-sessions")
    assert conn.status == 200

    assert refresh(client, first["refresh_token"])["error"] == "invalid_grant"
    assert refresh(client, second["refresh_token"])["error"] == "invalid_grant"
  end

  # https://github.com/MudrockSoftware/authmk/issues/1
  test "a revoked refresh token can't be used, even at once", %{
    browser: browser,
    client: client
  } do
    {browser, _user} = sign_up(browser)
    tokens = tokens_for(browser, client)

    {_server, conn} =
      post(client_server(client), "/oauth2/revoke", %{token: tokens["refresh_token"]})

    assert conn.status == 200
    assert refresh(client, tokens["refresh_token"])["error"] == "invalid_grant"
  end

  # https://github.com/MudrockSoftware/authmk/issues/1
  test "a leaked refresh token ends its chain, and trying again doesn't revive it", %{
    browser: browser,
    client: client
  } do
    {browser, _user} = sign_up(browser)
    leaked = tokens_for(browser, client)["refresh_token"]
    current = refresh(client, leaked)["refresh_token"]

    # Long after its use, the old token shows up again.
    Repo.update_all(where("oauth_refresh_tokens", [r], not is_nil(r.revoked_at)),
      set: [revoked_at: DateTime.add(DateTime.utc_now(), -60)]
    )

    assert refresh(client, leaked)["error"] == "invalid_grant"
    assert refresh(client, leaked)["error"] == "invalid_grant"
    assert refresh(client, current)["error"] == "invalid_grant"
  end

  # https://github.com/MudrockSoftware/authmk/issues/1
  test "a banned user gets no tokens, even after their session expired", %{
    browser: browser,
    client: client
  } do
    {browser, user} = sign_up(browser)
    tokens = tokens_for(browser, client)
    expire_sessions()

    {admin, admin_user} = sign_up(Browser.new(Auth), %{email: "admin@example.com"})
    module = Authmk.Store.module(Authmk.Context.new(Auth.config()), :user)
    Repo.update_all(where(module, id: ^admin_user["id"]), set: [role: "admin"])

    {admin, conn} = post(admin, "/admin/ban-user", %{user_id: user["id"]})
    assert json(conn)["user"]["banned"] == true
    assert refresh(client, tokens["refresh_token"])["error"] == "invalid_grant"

    # The ban is lifted: a fresh sign-in through the client works again.
    {_admin, _conn} = post(admin, "/admin/unban-user", %{user_id: user["id"]})
    {browser, _conn} = post(Browser.new(Auth), "/sign-in/email", credentials())
    assert tokens_for(browser, client)["access_token"]
  end

  # https://github.com/MudrockSoftware/authmk/issues/1
  test "a user their directory deactivated gets no tokens", %{browser: browser, client: client} do
    {owner, _user} = sign_up(browser, %{email: "owner@acme.example"})
    {_owner, conn} = post(owner, "/organization/create", %{name: "Acme", slug: "acme"})
    {:ok, connection} = SCIM.create_connection(Auth, organization_id: json(conn)["id"])

    directory = %{
      Browser.new(Auth)
      | origin: nil,
        headers: [{"authorization", "Bearer " <> connection.token}]
    }

    {_directory, conn} =
      Browser.request(directory, :post, "/scim/v2/Users", %{"userName" => "ada@acme.example"})

    assert conn.status == 201
    scim_id = json(conn)["id"]

    user = Authmk.Testing.get_user_by(Auth, email: "ada@acme.example")
    %{cookies: cookies} = Authmk.Testing.create_session(Auth, user)
    tokens = tokens_for(Browser.new(Auth, cookies: cookies), client)
    expire_sessions()

    {_directory, conn} =
      Browser.request(directory, :patch, "/scim/v2/Users/" <> scim_id, %{
        "schemas" => ["urn:ietf:params:scim:api:messages:2.0:PatchOp"],
        "Operations" => [%{"op" => "replace", "path" => "active", "value" => false}]
      })

    assert json(conn)["active"] == false
    assert refresh(client, tokens["refresh_token"])["error"] == "invalid_grant"
  end

  defp credentials, do: %{email: "ada@example.com", password: "correct horse"}
end
