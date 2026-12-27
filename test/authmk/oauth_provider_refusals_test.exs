defmodule Authmk.OAuthProviderRefusalsTest do
  # Requests clients get wrong, or that aren't theirs to make: each refused
  # with its own error, and nothing given out. Here the issuer and the pages
  # are on other hosts than the endpoints, as `issuer:` and `login_page:` allow.
  use Authmk.EmulationCase, async: true

  import Ecto.Query

  alias Authmk.Plugins.OAuthProvider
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
        {Authmk.Plugins.OAuthProvider,
         issuer: "https://login.example",
         login_page: "https://www.example/sign-in",
         consent_page: "/consent",
         scopes: ["openid", "offline_access", "read"],
         resources: ["https://api.example.com", "https://files.example.com"]}
      ]
  end

  @moduletag auth: Auth

  @redirect_uri "https://client.example/cb"
  @token_url "http://localhost:4000/auth/oauth2/token"
  @assertion_type "urn:ietf:params:oauth:client-assertion-type:jwt-bearer"

  defp create_client(metadata \\ %{}) do
    defaults = %{
      "redirect_uris" => [@redirect_uri],
      "grant_types" => ["authorization_code", "refresh_token"],
      "scope" => "openid offline_access read"
    }

    {:ok, client} =
      OAuthProvider.create_client(Auth, Map.merge(defaults, metadata), skip_consent: true)

    client
  end

  # The client's server, authenticated with its secret.
  defp call(client, path, params, headers \\ []) do
    basic = "Basic " <> Base.encode64(client.client_id <> ":" <> client.client_secret)
    send_to(path, params, [{"authorization", basic} | headers])
  end

  defp send_to(path, params, headers \\ []) do
    {_server, conn} = post(%{Browser.new(Auth) | origin: nil, headers: headers}, path, params)
    {conn.status, json(conn)}
  end

  @verifier String.duplicate("verifier-", 6)

  defp request(client, params \\ %{}) do
    Map.merge(
      %{
        response_type: "code",
        client_id: client.client_id,
        redirect_uri: @redirect_uri,
        scope: "openid offline_access read",
        code_challenge: :sha256 |> :crypto.hash(@verifier) |> Base.url_encode64(padding: false),
        code_challenge_method: "S256"
      },
      params
    )
  end

  # The query the browser is sent back to the client with.
  defp authorize(browser, params) do
    {_browser, conn} = get(browser, "/oauth2/authorize", params)
    @redirect_uri <> "?" <> query = redirected_to(conn)
    URI.decode_query(query)
  end

  defp code_params(code),
    do: %{
      grant_type: "authorization_code",
      code: code,
      redirect_uri: @redirect_uri,
      code_verifier: @verifier
    }

  defp tokens(browser, client, params \\ %{}) do
    %{"code" => code} = authorize(browser, request(client, params))
    {200, tokens} = call(client, "/oauth2/token", code_params(code))
    tokens
  end

  defp active?(client, token) do
    {200, body} = call(client, "/oauth2/introspect", %{token: token})
    body["active"]
  end

  test "authorization requests: the client is told what's wrong", %{browser: browser} do
    client = create_client()

    # Not signed in: to the sign-in page, wherever it is.
    {browser, conn} = get(browser, "/oauth2/authorize", request(client))
    assert "https://www.example/sign-in?" <> _ = redirected_to(conn)
    {browser, _user} = sign_up(browser)

    for {params, error} <- [
          {%{resource: "https://evil.example"}, "invalid_target"},
          {%{max_age: "soon"}, "invalid_request"},
          {%{max_age: "-1"}, "invalid_request"},
          {%{response_type: "token"}, "unsupported_response_type"},
          {%{scope: ""}, "invalid_scope"},
          {%{scope: "openid admin"}, "invalid_scope"},
          {%{code_challenge: "short"}, "invalid_request"},
          {%{code_challenge_method: "plain"}, "invalid_request"}
        ] do
      answer = authorize(browser, request(client, params))
      assert answer["error"] == error, inspect({params, answer})
      assert answer["iss"] == "https://login.example"
      refute answer["code"]
    end

    # PKCE is required unless the client was registered without it.
    without_pkce = Map.drop(request(client), [:code_challenge, :code_challenge_method])
    assert authorize(browser, without_pkce)["error"] == "invalid_request"

    machine = create_client(%{"grant_types" => ["client_credentials"]})
    assert authorize(browser, request(machine))["error"] == "unauthorized_client"
  end

  test "authorization requests: params that aren't text are refused", %{browser: browser} do
    client = create_client()
    {browser, _user} = sign_up(browser)

    for name <- ~w(response_type scope state nonce prompt code_challenge code_challenge_method),
        shape <- ["[]", "[a]"] do
      params = client |> request() |> Map.delete(String.to_atom(name))
      answer = authorize(browser, Map.put(params, name <> shape, "x"))

      assert %{"error" => "invalid_request", "error_description" => description} = answer
      assert description == "#{name} must be a string"
      refute answer["code"]

      pushed = Map.put(params, name, if(shape == "[]", do: ["x"], else: %{a: "x"}))
      assert {400, %{"error" => "invalid_request"}} = call(client, "/oauth2/par", pushed)
    end
  end

  test "secrets and scopes that aren't text are refused" do
    client = create_client(%{"grant_types" => ["client_credentials"], "scope" => "read"})
    grant = %{grant_type: "client_credentials"}

    for value <- [["x"], %{a: "x"}, 1] do
      for path <- ~w(/oauth2/token /oauth2/introspect /oauth2/revoke) do
        params = Map.merge(grant, %{token: "x", client_secret: value})
        assert {401, %{"error" => "invalid_client"}} = call(client, path, params)
      end

      # Not the client's every scope, as with none.
      assert {400, %{"error" => "invalid_scope"}} =
               call(client, "/oauth2/token", Map.put(grant, :scope, value))
    end

    assert {200, %{"access_token" => _}} = call(client, "/oauth2/token", grant)
  end

  test "pushed requests are checked when pushed", %{browser: browser} do
    client = create_client()
    push = &call(client, "/oauth2/par", request(client, &1))

    for {params, error} <- [
          {%{request_uri: "urn:ietf:params:oauth:request_uri:x"}, "invalid_request"},
          {%{redirect_uri: "https://evil.example/cb"}, "invalid_request"},
          {%{resource: ["https://api.example.com"]}, "invalid_target"},
          {%{max_age: %{}}, "invalid_request"}
        ] do
      assert {400, %{"error" => ^error} = answer} = push.(params)
      refute answer["request_uri"]
    end

    # The reference alone doesn't do: the client has to be named.
    {201, %{"request_uri" => request_uri}} = push.(%{max_age: 3600})
    {browser, _user} = sign_up(browser)
    {_browser, conn} = get(browser, "/oauth2/authorize", %{request_uri: request_uri})
    assert redirected_to(conn) =~ "/auth/error?error=invalid_request_uri"
  end

  test "a code only works as it was issued", %{browser: browser} do
    client = create_client()
    other = create_client()
    {browser, _user} = sign_up(browser)
    new_code = fn params -> authorize(browser, request(client, params))["code"] end

    for {client, changes, error} <- [
          {other, %{}, "invalid_grant"},
          {client, %{redirect_uri: "https://client.example/other"}, "invalid_grant"},
          {client, %{redirect_uri: nil}, "invalid_grant"},
          {client, %{code_verifier: String.duplicate("x", 50)}, "invalid_grant"},
          {client, %{code_verifier: "short"}, "invalid_grant"},
          {client, %{code_verifier: nil}, "invalid_grant"},
          {client, %{resource: "https://files.example.com"}, "invalid_target"},
          {client, %{grant_type: nil}, "invalid_request"},
          {client, %{grant_type: "password"}, "unsupported_grant_type"},
          {client, %{grant_type: "client_credentials"}, "unauthorized_client"}
        ] do
      params =
        %{resource: "https://api.example.com"}
        |> new_code.()
        |> code_params()
        |> Map.merge(changes)

      assert {400, %{"error" => ^error} = answer} = call(client, "/oauth2/token", params)
      refute answer["access_token"]
    end

    # A client registered without PKCE: its codes take no verifier.
    legacy = create_client(%{"require_pkce" => false})
    plain = Map.drop(request(legacy), [:code_challenge, :code_challenge_method])
    %{"code" => code} = authorize(browser, plain)
    assert {400, %{"error" => "invalid_grant"}} = call(legacy, "/oauth2/token", code_params(code))
    %{"code" => code} = authorize(browser, plain)
    params = Map.delete(code_params(code), :code_verifier)
    assert {200, %{"access_token" => _}} = call(legacy, "/oauth2/token", params)
  end

  test "refresh tokens: not past their time, scopes, resource or client", %{browser: browser} do
    client = create_client()
    {browser, _user} = sign_up(browser)
    tokens = tokens(browser, client, %{resource: "https://api.example.com"})
    params = %{grant_type: "refresh_token", refresh_token: tokens["refresh_token"]}

    for {changes, error} <- [
          {%{resource: "https://files.example.com"}, "invalid_target"},
          {%{scope: "read admin"}, "invalid_scope"},
          {%{scope: ["read"]}, "invalid_scope"},
          {%{refresh_token: nil}, "invalid_grant"}
        ] do
      assert {400, %{"error" => ^error}} =
               call(client, "/oauth2/token", Map.merge(params, changes))
    end

    assert {400, %{"error" => "invalid_grant"}} = call(create_client(), "/oauth2/token", params)

    # None of that used it up.
    assert {200, %{"refresh_token" => rotated}} = call(client, "/oauth2/token", params)

    past = DateTime.add(DateTime.utc_now(), -1)
    Repo.update_all(from(t in "oauth_refresh_tokens"), set: [expires_at: past])

    assert {400, %{"error" => "invalid_grant", "error_description" => description}} =
             call(client, "/oauth2/token", %{params | refresh_token: rotated})

    assert description =~ "expired"
    refute active?(client, rotated)
  end

  test "client credentials: only for resources there are" do
    client = create_client(%{"grant_types" => ["client_credentials"], "scope" => "read"})
    params = %{grant_type: "client_credentials"}

    assert {400, %{"error" => "invalid_target"}} =
             call(client, "/oauth2/token", Map.put(params, :resource, "https://evil.example"))

    assert {200, %{"access_token" => _}} = call(client, "/oauth2/token", params)
  end

  test "introspection and revocation need the client, and only touch its own", %{
    browser: browser
  } do
    client = create_client()
    {browser, _user} = sign_up(browser)
    tokens = tokens(browser, client)

    for path <- ["/oauth2/introspect", "/oauth2/revoke"] do
      params = %{token: tokens["access_token"]}
      assert {401, %{"error" => "invalid_client"}} = send_to(path, params)

      assert {401, %{"error" => "invalid_client"}} =
               call(%{client | client_secret: "wrong"}, path, params)
    end

    # A public client can't ask about tokens.
    public = create_client(%{"token_endpoint_auth_method" => "none"})
    params = %{client_id: public.client_id, token: tokens["access_token"]}
    assert {401, %{"error" => "invalid_client"}} = send_to("/oauth2/introspect", params)

    assert {200, %{"active" => false}} = call(client, "/oauth2/introspect", %{})
    assert {200, %{"active" => false}} = call(client, "/oauth2/introspect", %{token: "x"})

    # Someone else's, unknown or missing tokens: the same answer, no effect.
    other = create_client()

    for {client, params} <- [
          {other, %{token: tokens["access_token"]}},
          {other, %{token: tokens["refresh_token"]}},
          {client, %{token: "unknown"}},
          {client, %{}}
        ] do
      assert {200, %{}} == call(client, "/oauth2/revoke", params)
    end

    assert active?(client, tokens["access_token"])

    assert {200, %{"iss" => "https://login.example"}} =
             call(client, "/oauth2/introspect", %{token: tokens["access_token"]})

    # Its own: the access token alone, then the refresh token.
    assert {200, %{}} == call(client, "/oauth2/revoke", %{token: tokens["access_token"]})
    refute active?(client, tokens["access_token"])
    assert active?(client, tokens["refresh_token"])
    assert {200, %{}} == call(client, "/oauth2/revoke", %{token: tokens["refresh_token"]})
    refute active?(client, tokens["refresh_token"])
  end

  describe "client assertions" do
    setup do
      jwk = JOSE.JWK.generate_key({:ec, "P-256"})
      {_kty, public} = jwk |> JOSE.JWK.to_public() |> JOSE.JWK.to_map()

      client =
        create_client(%{
          "grant_types" => ["client_credentials"],
          "scope" => "read",
          "token_endpoint_auth_method" => "private_key_jwt",
          "jwks" => %{"keys" => [public]}
        })

      %{client: client, jwk: jwk}
    end

    defp claims(client, changes) do
      defaults = %{
        "iss" => client.client_id,
        "aud" => @token_url,
        "exp" => System.system_time(:second) + 60,
        "jti" => Base.encode16(:crypto.strong_rand_bytes(8))
      }

      defaults |> Map.merge(changes) |> Map.reject(fn {_key, value} -> is_nil(value) end)
    end

    defp sign(jwk, claims, header \\ %{"alg" => "ES256"}) do
      {_alg, token} = jwk |> JOSE.JWT.sign(header, claims) |> JOSE.JWS.compact()
      token
    end

    defp with_assertion(assertion) do
      send_to("/oauth2/token", %{
        grant_type: "client_credentials",
        client_assertion_type: @assertion_type,
        client_assertion: assertion
      })
    end

    test "only the client's own, for this server, now, once", %{client: client, jwk: jwk} do
      now = System.system_time(:second)
      good = sign(jwk, claims(client, %{}))
      [header, payload, signature] = String.split(good, ".")
      basic = create_client()
      hmac = JOSE.JWK.from_oct("a secret of the attacker's choosing!")

      for bad <- [
            sign(jwk, claims(client, %{"aud" => "https://elsewhere.example"})),
            sign(jwk, claims(client, %{"exp" => now - 120})),
            sign(jwk, claims(client, %{"exp" => now + 86_400})),
            sign(jwk, claims(client, %{"exp" => nil})),
            sign(jwk, claims(client, %{"jti" => nil})),
            sign(jwk, claims(client, %{"iss" => nil})),
            sign(jwk, claims(client, %{"iss" => "nobody"})),
            # That client has a secret, and no keys.
            sign(jwk, claims(basic, %{})),
            sign(JOSE.JWK.generate_key({:ec, "P-256"}), claims(client, %{})),
            sign(hmac, claims(client, %{}), %{"alg" => "HS256"}),
            Enum.join([Base.url_encode64("[]", padding: false), payload, signature], "."),
            Enum.join(["!", payload, signature], "."),
            Enum.join([header, "!", signature], "."),
            "nonsense",
            nil,
            ["x"]
          ] do
        assert {401, %{"error" => "invalid_client"}} = with_assertion(bad)
      end

      assert {200, %{"access_token" => _}} = with_assertion(good)
      assert {401, %{"error" => "invalid_client"}} = with_assertion(good)
    end
  end

  describe "DPoP proofs" do
    defp proof(jwk, changes, header \\ %{}) do
      {_kty, public} = jwk |> JOSE.JWK.to_public() |> JOSE.JWK.to_map()

      claims =
        %{
          "htm" => "POST",
          "htu" => @token_url,
          "iat" => System.system_time(:second),
          "jti" => Base.encode16(:crypto.strong_rand_bytes(8))
        }
        |> Map.merge(changes)
        |> Map.reject(fn {_key, value} -> is_nil(value) end)

      sign(
        jwk,
        claims,
        Map.merge(%{"alg" => "ES256", "typ" => "dpop+jwt", "jwk" => public}, header)
      )
    end

    test "that aren't for this request are refused" do
      client = create_client(%{"grant_types" => ["client_credentials"], "scope" => "read"})
      jwk = JOSE.JWK.generate_key({:ec, "P-256"})
      {_kty, private} = JOSE.JWK.to_map(jwk)

      {_kty, other} =
        JOSE.JWK.generate_key({:ec, "P-256"}) |> JOSE.JWK.to_public() |> JOSE.JWK.to_map()

      now = System.system_time(:second)
      token = &call(client, "/oauth2/token", %{grant_type: "client_credentials"}, [{"dpop", &1}])

      for bad <- [
            proof(jwk, %{"htm" => "GET"}),
            proof(jwk, %{"htu" => "https://elsewhere.example/token"}),
            proof(jwk, %{"htu" => nil}),
            proof(jwk, %{"jti" => nil}),
            proof(jwk, %{"iat" => now - 600}),
            proof(jwk, %{"iat" => nil}),
            proof(jwk, %{}, %{"typ" => "JWT"}),
            proof(jwk, %{}, %{"jwk" => other}),
            proof(jwk, %{}, %{"jwk" => private}),
            "nonsense"
          ] do
        assert {400, %{"error" => "invalid_dpop_proof"}} = token.(bad)
      end

      good = proof(jwk, %{"htu" => @token_url <> "?ignored=1"})
      assert {200, %{"token_type" => "DPoP"}} = token.(good)
      assert {400, %{"error" => "invalid_dpop_proof"}} = token.(good)
    end
  end

  describe "signing out through a client" do
    test "without a logout page, only with the session's own ID token", %{browser: browser} do
      client = create_client(%{"post_logout_redirect_uris" => ["https://client.example/bye"]})
      {browser, _user} = sign_up(browser)
      %{"id_token" => id_token} = tokens(browser, client)
      [header, payload, _signature] = String.split(id_token, ".")
      forged = Enum.join([header, payload, Base.url_encode64("x", padding: false)], ".")
      bye = "https://client.example/bye"

      for params <- [
            %{},
            %{client_id: client.client_id, post_logout_redirect_uri: bye},
            %{id_token_hint: forged},
            %{id_token_hint: "nonsense", client_id: client.client_id},
            # Back to somewhere, but on whose word?
            %{post_logout_redirect_uri: bye},
            %{client_id: "nobody", post_logout_redirect_uri: bye}
          ] do
        {browser, conn} = get(browser, "/oauth2/end-session", params)
        assert "http://localhost:4000/auth/error?" <> _ = redirected_to(conn)
        {_browser, conn} = get(browser, "/get-session")
        assert json(conn)["user"], inspect(params)
      end

      # Its own ID token does, and without a URI it ends on this site.
      {browser, conn} = get(browser, "/oauth2/end-session", %{id_token_hint: id_token})
      assert redirected_to(conn) == "/"
      {browser, conn} = get(browser, "/get-session")
      assert json(conn) == nil

      # Signed out already: just on to where the client says.
      params = %{id_token_hint: id_token, post_logout_redirect_uri: bye}
      {_browser, conn} = get(browser, "/oauth2/end-session", params)
      assert redirected_to(conn) == bye
    end
  end
end
