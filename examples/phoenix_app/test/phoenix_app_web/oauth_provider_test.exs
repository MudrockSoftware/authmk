defmodule PhoenixAppWeb.OAuthProviderTest do
  # SQLite takes one writer at a time: tests that write run one by one.
  use PhoenixAppWeb.ConnCase, async: false

  alias Authmk.Plugins.OAuthProvider

  @user %{email: "ada@example.com", password: "correct horse", name: "Ada"}
  @redirect_uri "https://other-app.example/callback"

  defp from_browser(conn), do: put_req_header(conn, "origin", "http://localhost:4000")
  defp query(url), do: URI.decode_query(URI.parse(url).query)

  test "another app signs its users in with this one", %{conn: conn} do
    {:ok, client} =
      OAuthProvider.create_client(PhoenixApp.Auth, %{
        "client_name" => "Other App",
        "redirect_uris" => [@redirect_uri],
        "grant_types" => ["authorization_code", "refresh_token"],
        "scope" => "openid profile offline_access"
      })

    verifier = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
    challenge = :sha256 |> :crypto.hash(verifier) |> Base.url_encode64(padding: false)

    conn = conn |> from_browser() |> post("/auth/sign-up/email", @user)
    user_id = json_response(conn, 200)["user"]["id"]

    conn =
      conn
      |> recycle()
      |> get("/auth/oauth2/authorize", %{
        response_type: "code",
        client_id: client.client_id,
        redirect_uri: @redirect_uri,
        scope: "openid profile offline_access",
        code_challenge: challenge,
        code_challenge_method: "S256"
      })

    # Signed in already: straight to the consent page, which names the app.
    consent_page = redirected_to(conn)
    assert "http://localhost:4000/consent?" <> _ = consent_page
    path = URI.parse(consent_page)
    page = conn |> recycle() |> get(path.path <> "?" <> path.query)
    assert html_response(page, 200) =~ "Other App wants to sign you in"

    conn =
      conn
      |> recycle()
      |> from_browser()
      |> post("/auth/oauth2/consent", %{
        oauth_query: query(consent_page)["oauth_query"],
        accept: true
      })

    code = query(json_response(conn, 200)["url"])["code"]

    tokens =
      client
      |> token(%{
        grant_type: "authorization_code",
        code: code,
        redirect_uri: @redirect_uri,
        code_verifier: verifier
      })
      |> json_response(200)

    profile =
      build_conn()
      |> put_req_header("authorization", "Bearer " <> tokens["access_token"])
      |> get("/api/profile")

    assert json_response(profile, 200) == %{"name" => "Ada"}
    assert build_conn() |> get("/api/profile") |> response(401)

    # The user's account page lists the apps they allowed.
    assert [%{"client_name" => "Other App"}] =
             conn
             |> recycle()
             |> get("/auth/oauth2/get-consents")
             |> json_response(200)
             |> Map.fetch!("consents")

    # Signing out here ends the other app's tokens too, refresh token included.
    conn |> recycle() |> from_browser() |> post("/auth/sign-out") |> json_response(200)

    assert client
           |> token(%{grant_type: "refresh_token", refresh_token: tokens["refresh_token"]})
           |> json_response(400)
           |> Map.fetch!("error") == "invalid_grant"

    # An admin takes the consent back for the user: the app has to ask again.
    assert :ok = OAuthProvider.revoke_consent(PhoenixApp.Auth, user_id, client.client_id)
    assert OAuthProvider.list_consents(PhoenixApp.Auth, user_id) == []
  end

  # The other app's server, calling the token endpoint with its secret.
  defp token(client, params) do
    build_conn()
    |> put_req_header(
      "authorization",
      "Basic " <> Base.encode64(client.client_id <> ":" <> client.client_secret)
    )
    |> post("/auth/oauth2/token", params)
  end
end
