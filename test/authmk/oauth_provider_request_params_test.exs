defmodule Authmk.OAuthProviderRequestParamsTest do
  # Authorization request params beyond the basics: response_mode=form_post,
  # login_hint, acr_values (with acr and amr in the ID token), id_token_hint.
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
        {Authmk.Plugins.JWT, algorithm: "RS256"},
        {Authmk.Plugins.OAuthProvider,
         login_page: "/sign-in",
         consent_page: "/consent",
         scopes: ["openid", "email"],
         trusted_clients: [],
         authentication_context: &__MODULE__.authentication_context/2,
         client_options: &__MODULE__.client_options/2}
      ]

    def client_options(%{name: "Defaults App"}, _ctx),
      do: [default_scopes: ["email", "not-allowed"]]

    def client_options(_client, _ctx), do: []

    def authentication_context(%{acr_values: acr_values, session: session}, _ctx) do
      true = is_map(session)
      %{acr: if("gold" in acr_values, do: "gold", else: "silver"), amr: ["pwd"]}
    end
  end

  @moduletag auth: Auth

  @redirect_uri "https://client.example/callback"

  setup do
    {:ok, client} =
      OAuthProvider.create_client(
        Auth,
        %{
          "client_name" => "Client App",
          "redirect_uris" => [@redirect_uri],
          "grant_types" => ["authorization_code"],
          "scope" => "openid email"
        },
        skip_consent: true
      )

    %{client: client}
  end

  defp query(url), do: URI.decode_query(URI.parse(url).query || "")

  defp params(client, extra) do
    verifier = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
    challenge = :sha256 |> :crypto.hash(verifier) |> Base.url_encode64(padding: false)

    params =
      Map.merge(
        %{
          response_type: "code",
          client_id: client.client_id,
          redirect_uri: @redirect_uri,
          scope: "openid email",
          state: "s",
          code_challenge: challenge,
          code_challenge_method: "S256"
        },
        extra
      )

    {params, verifier}
  end

  defp tokens(client, code, verifier) do
    credentials = Base.encode64(client.client_id <> ":" <> client.client_secret)

    server = %{
      Browser.new(Auth)
      | headers: [{"authorization", "Basic " <> credentials}],
        origin: nil
    }

    {_server, conn} =
      post(server, "/oauth2/token", %{
        grant_type: "authorization_code",
        code: code,
        redirect_uri: @redirect_uri,
        code_verifier: verifier
      })

    json(conn)
  end

  defp claims(token), do: JOSE.JWT.peek_payload(token).fields

  test "form_post: the code comes in a posted form, through the login page", %{
    browser: browser,
    client: client
  } do
    {params, verifier} =
      params(client, %{
        response_mode: "form_post",
        login_hint: "ada@example.com",
        acr_values: "gold"
      })

    {browser, conn} = get(browser, "/oauth2/authorize", params)
    sign_in_page = redirected_to(conn)
    assert query(sign_in_page)["login_hint"] == "ada@example.com"
    assert query(sign_in_page)["acr_values"] == "gold"

    {browser, _user} = sign_up(browser)

    {browser, conn} =
      post(browser, "/oauth2/continue", %{oauth_query: query(sign_in_page)["oauth_query"]})

    form_post = json(conn)["url"]
    assert "http://localhost:4000/auth/oauth2/form-post?response=" <> _ = form_post
    refute form_post =~ "code="

    {_browser, conn} = get(browser, "/oauth2/form-post", query(form_post))
    assert conn.status == 200
    assert Plug.Conn.get_resp_header(conn, "cache-control") == ["no-store"]
    page = LazyHTML.from_document(conn.resp_body)
    assert LazyHTML.attribute(LazyHTML.query(page, "form"), "action") == [@redirect_uri]

    fields =
      page
      |> LazyHTML.query("input[type=hidden]")
      |> Enum.map(&{hd(LazyHTML.attribute(&1, "name")), hd(LazyHTML.attribute(&1, "value"))})
      |> Map.new()

    assert fields["state"] == "s"
    assert fields["iss"] == "http://localhost:4000/auth"

    id = claims(tokens(client, fields["code"], verifier)["id_token"])
    assert id["acr"] == "gold"
    assert id["amr"] == ["pwd"]

    # A changed answer is refused.
    {_browser, conn} =
      get(browser, "/oauth2/form-post", %{response: query(form_post)["response"] <> "x"})

    assert conn.status == 400
  end

  test "errors go by form_post too, and unknown response modes are refused", %{
    browser: browser,
    client: client
  } do
    {params, _verifier} = params(client, %{response_mode: "form_post", prompt: "none"})
    {_browser, conn} = get(browser, "/oauth2/authorize", params)
    assert "http://localhost:4000/auth/oauth2/form-post?" <> _ = redirected_to(conn)

    {params, _verifier} = params(client, %{response_mode: "fragment"})
    {_browser, conn} = get(browser, "/oauth2/authorize", params)
    assert query(redirected_to(conn))["error"] == "invalid_request"
  end

  test "an id_token_hint for someone else asks for a sign-in", %{browser: browser, client: client} do
    {browser, _user} = sign_up(browser)
    {params, verifier} = params(client, %{})
    {browser, conn} = get(browser, "/oauth2/authorize", params)
    code = query(redirected_to(conn))["code"]
    id_token = tokens(client, code, verifier)["id_token"]
    assert claims(id_token)["acr"] == "silver"

    # Their own: straight on.
    {params, _verifier} = params(client, %{id_token_hint: id_token, prompt: "none"})
    {_browser, conn} = get(browser, "/oauth2/authorize", params)
    assert query(redirected_to(conn))["code"]

    # Someone else's: a sign-in.
    {other, _user} = sign_up(Browser.new(Auth), %{email: "grace@example.com"})
    {params, _verifier} = params(client, %{id_token_hint: id_token, prompt: "none"})
    {_other, conn} = get(other, "/oauth2/authorize", params)
    assert query(redirected_to(conn))["error"] == "login_required"
  end

  test "a client's default scopes come without being asked for", %{browser: browser} do
    {:ok, client} =
      OAuthProvider.create_client(
        Auth,
        %{
          "client_name" => "Defaults App",
          "redirect_uris" => [@redirect_uri],
          "grant_types" => ["authorization_code"]
        },
        skip_consent: true
      )

    {browser, _user} = sign_up(browser)
    {params, verifier} = params(client, %{scope: "openid"})
    {_browser, conn} = get(browser, "/oauth2/authorize", params)
    code = query(redirected_to(conn))["code"]
    assert tokens(client, code, verifier)["scope"] == "openid email"
  end
end
