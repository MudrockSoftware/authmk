defmodule Authmk.OAuthProviderConsentsTest do
  # Users see the clients they agreed to, and can take that back: the
  # client must ask again, and its tokens for them end.
  use Authmk.EmulationCase, async: true

  alias Authmk.Plugins.OAuthProvider
  alias Authmk.Test.Browser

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
        {Authmk.Plugins.OAuthProvider,
         login_page: "/sign-in", consent_page: "/consent", scopes: ["openid", "offline_access"]}
      ]
  end

  @moduletag auth: Auth

  @redirect_uri "https://client.example/cb"

  setup do
    {:ok, client} =
      OAuthProvider.create_client(Auth, %{
        "client_name" => "Grafana",
        "redirect_uris" => [@redirect_uri],
        "grant_types" => ["authorization_code", "refresh_token"],
        "scope" => "openid offline_access"
      })

    %{client: client}
  end

  defp query(url), do: URI.decode_query(URI.parse(url).query)

  defp authorize(browser, client, challenge) do
    get(browser, "/oauth2/authorize", %{
      response_type: "code",
      client_id: client.client_id,
      redirect_uri: @redirect_uri,
      scope: "openid offline_access",
      code_challenge: challenge,
      code_challenge_method: "S256"
    })
  end

  defp tokens_with_consent(browser, client) do
    {_browser, code, verifier} = code_with_consent(browser, client)
    server = server(client)
    {server, exchange(server, code, verifier)}
  end

  defp code_with_consent(browser, client) do
    verifier = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
    challenge = :sha256 |> :crypto.hash(verifier) |> Base.url_encode64(padding: false)

    {browser, conn} = authorize(browser, client, challenge)
    assert "http://localhost:4000/consent?" <> _ = consent_page = redirected_to(conn)

    {browser, conn} =
      post(browser, "/oauth2/consent", %{
        oauth_query: query(consent_page)["oauth_query"],
        accept: true
      })

    {browser, query(json(conn)["url"])["code"], verifier}
  end

  defp server(client) do
    credentials = Base.encode64(client.client_id <> ":" <> client.client_secret)
    %{Browser.new(Auth) | origin: nil, headers: [{"authorization", "Basic " <> credentials}]}
  end

  defp exchange(server, code, verifier) do
    {_server, conn} =
      post(server, "/oauth2/token", %{
        grant_type: "authorization_code",
        code: code,
        redirect_uri: @redirect_uri,
        code_verifier: verifier
      })

    json(conn)
  end

  defp active?(server, token) do
    {_server, conn} = post(server, "/oauth2/introspect", %{token: token})
    json(conn)["active"]
  end

  test "a user lists and revokes their consents", %{browser: browser, client: client} do
    {browser, user} = sign_up(browser)
    {server, tokens} = tokens_with_consent(browser, client)
    assert active?(server, tokens["access_token"])

    {browser, conn} = get(browser, "/oauth2/get-consents")

    assert [%{"client_id" => client_id, "client_name" => "Grafana", "scopes" => scopes}] =
             json(conn)["consents"]

    assert client_id == client.client_id
    assert scopes == ["openid", "offline_access"]
    assert [%{client_id: ^client_id}] = OAuthProvider.list_consents(Auth, user["id"])

    {browser, conn} = post(browser, "/oauth2/revoke-consent", %{client_id: client.client_id})
    assert json(conn) == %{"success" => true}

    refute active?(server, tokens["access_token"])
    refute active?(server, tokens["refresh_token"])

    {browser, conn} = get(browser, "/oauth2/get-consents")
    assert json(conn)["consents"] == []

    # The client has to ask again.
    {browser, conn} = authorize(browser, client, String.duplicate("a", 43))
    assert "http://localhost:4000/consent?" <> _ = redirected_to(conn)

    {_browser, conn} = post(browser, "/oauth2/revoke-consent", %{client_id: client.client_id})
    assert json(conn)["error"]["code"] == "consent_not_found"
  end

  # Regression: a code issued before the revoke still got tokens after it.
  test "a code from before the revoke gets no tokens", %{browser: browser, client: client} do
    {browser, _user} = sign_up(browser)
    {browser, code, verifier} = code_with_consent(browser, client)

    {_browser, conn} = post(browser, "/oauth2/revoke-consent", %{client_id: client.client_id})
    assert json(conn) == %{"success" => true}

    assert %{"error" => "invalid_grant"} = exchange(server(client), code, verifier)
  end

  test "revoking from server code", %{browser: browser, client: client} do
    {browser, user} = sign_up(browser)
    {server, tokens} = tokens_with_consent(browser, client)

    assert :ok = OAuthProvider.revoke_consent(Auth, user["id"], client.client_id)
    refute active?(server, tokens["refresh_token"])
    assert OAuthProvider.list_consents(Auth, user["id"]) == []

    assert {:error, %Authmk.Error{code: :consent_not_found}} =
             OAuthProvider.revoke_consent(Auth, user["id"], "no-such-client")
  end
end
