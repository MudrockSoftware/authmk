defmodule Authmk.RunTest do
  # Authmk.run/4: an app's own page (a controller action) running an
  # endpoint and showing its result, as it would without JavaScript.
  use Authmk.EmulationCase, async: true

  import Plug.Conn, only: [put_req_header: 3]

  alias Authmk.Test.{Browser, Repo}

  defmodule Auth do
    use Authmk,
      otp_app: :authmk,
      repo: Authmk.Test.Repo,
      base_url: "http://localhost:4000",
      background: :inline,
      rate_limit: [enabled: false],
      app_name: "Acme",
      plugins: [Authmk.Plugins.EmailPassword, Authmk.Plugins.TwoFactor]

    @impl Authmk
    def after_endpoint(endpoint, _ctx, result) do
      send(self(), {:after_endpoint, endpoint})
      result
    end
  end

  @moduletag auth: Auth

  @password "correct horse"

  # A request to the app's own page (not under /auth), from this browser.
  defp page_request(browser, method, opts \\ []) do
    conn =
      Enum.reduce(browser.cookies, Plug.Test.conn(method, "/account/two-factor"), fn
        {name, value}, conn -> Plug.Test.put_req_cookie(conn, name, value)
      end)

    case Keyword.get(opts, :origin, browser.origin) do
      nil -> conn
      origin -> put_req_header(conn, "origin", origin)
    end
  end

  test "gives a page what the endpoint answers", %{browser: browser} do
    {browser, _user} = sign_up(browser)
    conn = page_request(browser, :post)

    assert {:ok, %{totp_uri: uri, backup_codes: codes}, %Plug.Conn{}} =
             Authmk.run(Auth, conn, :enable_two_factor, %{"password" => @password})

    assert uri =~ "otpauth://totp/Acme:ada@example.com?"
    assert length(codes) == 10
    # The endpoint's hooks ran, as over HTTP.
    assert_received {:after_endpoint, :enable_two_factor}

    # It's the user's setup: confirming it over HTTP works with its secret.
    secret =
      uri |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query() |> Map.fetch!("secret")

    code = NimbleTOTP.verification_code(Base.decode32!(secret, padding: false))
    {_browser, conn} = Browser.post(browser, "/two-factor/verify-totp", %{code: code})
    assert Browser.json(conn)["status"] == true
  end

  test "puts the endpoint's cookies on the conn", %{browser: browser} do
    {_browser, _user} = sign_up(browser)
    conn = page_request(Browser.new(Auth), :post)

    assert {:ok, %{user: %{email: "ada@example.com"}}, conn} =
             Authmk.run(Auth, conn, :sign_in_email, %{
               "email" => "ada@example.com",
               "password" => @password
             })

    assert %{"authmk.session_token" => _cookie} = conn.resp_cookies
  end

  test "errors come back with the conn", %{browser: browser} do
    {browser, _user} = sign_up(browser)

    assert {:error, %Authmk.Error{code: :invalid_password}, %Plug.Conn{}} =
             Authmk.run(Auth, page_request(browser, :post), :enable_two_factor, %{
               "password" => "wrong"
             })

    assert {:error, %Authmk.Error{code: :unauthorized}, _conn} =
             Authmk.run(Auth, page_request(Browser.new(Auth), :post), :enable_two_factor, %{
               "password" => @password
             })

    assert {:error, %Authmk.Error{code: :validation_failed}, _conn} =
             Authmk.run(Auth, page_request(browser, :post), :sign_in_email, %{"email" => 1})

    assert {:error, %Authmk.Error{code: :not_found}, _conn} =
             Authmk.run(Auth, page_request(browser, :post), :no_such_endpoint, %{})
  end

  test "runs a changing endpoint only for a request that may change something", %{
    browser: browser
  } do
    {browser, _user} = sign_up(browser)

    assert {:error, %Authmk.Error{code: :method_not_allowed, status: 405}, _conn} =
             Authmk.run(Auth, page_request(browser, :get), :enable_two_factor, %{
               "password" => @password
             })

    # Reading is fine from a GET.
    assert {:ok, %{user: %{email: "ada@example.com"}}, _conn} =
             Authmk.run(Auth, page_request(browser, :get), :get_session)
  end

  test "checks the request's origin, as over HTTP", %{browser: browser} do
    {browser, _user} = sign_up(browser)
    conn = page_request(browser, :post, origin: "https://evil.example")

    assert {:error, %Authmk.Error{code: :invalid_origin}, _conn} =
             Authmk.run(Auth, conn, :enable_two_factor, %{"password" => @password})

    assert Repo.aggregate("two_factors", :count) == 0
  end
end
