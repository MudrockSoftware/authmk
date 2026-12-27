defmodule Authmk.RequestEdgesTest do
  # Requests off the usual path: other hosts, odd forms, broken bodies,
  # tenants and codes gone wrong.
  use Authmk.EmulationCase, async: true

  import ExUnit.CaptureLog

  alias Authmk.{Context, OTP, SignInMethod, Testing}
  alias Authmk.Phoenix.Controller
  alias Authmk.Plug.{FetchSession, RawBody}
  alias Authmk.Plugins.{AuditLog, JWT}

  defmodule Auth do
    use Authmk,
      otp_app: :authmk,
      repo: Authmk.Test.Repo,
      base_url: [allowed_hosts: ["app.example.com"], protocol: "https"],
      background: :inline,
      rate_limit: [enabled: false],
      tenant: &__MODULE__.tenant/1,
      schema: [
        user: [
          additional_fields: [
            handle: [type: :string, validate: [length: [min: 3], format: ~r/^[a-z]+$/]],
            age: [type: :integer, validate: [number: [greater_than: 17]]]
          ]
        ]
      ],
      plugins: [Authmk.Plugins.EmailPassword]

    def tenant(conn) do
      case Plug.Conn.get_req_header(conn, "x-tenant") do
        ["broken"] -> :not_a_string
        [tenant] -> tenant
        [] -> nil
      end
    end

    @impl Authmk
    def send_reset_password(link, _ctx), do: send(self(), {:email, :reset_password, link})
  end

  defmodule PlainAuth do
    use Authmk,
      otp_app: :authmk,
      repo: Authmk.Test.Repo,
      base_url: "http://localhost:4000",
      background: :inline,
      rate_limit: [enabled: false],
      password_hasher: Authmk.Password.Bcrypt,
      plugins: [
        Authmk.Plugins.EmailPassword,
        {Authmk.Plugins.EmailOTP, send_otp: &__MODULE__.send_otp/2},
        Authmk.Plugins.TwoFactor,
        Authmk.Plugins.SSO,
        AuditLog
      ],
      social_providers: [github: [client_id: "id", client_secret: "secret"]]

    def send_otp(message, _ctx), do: send(self(), {:otp, message})
  end

  defmodule BadURLAuth do
    use Authmk,
      otp_app: :authmk,
      repo: Authmk.Test.Repo,
      base_url: "http://localhost:4000",
      rate_limit: [enabled: false],
      endpoint_base_url: &__MODULE__.endpoint_base_url/1,
      social_providers: [github: [client_id: "id", client_secret: "secret"]]

    def endpoint_base_url(_ctx), do: "/auth"
  end

  @moduletag auth: Auth

  defp on_host(browser, host), do: %{browser | host: host, origin: "https://#{host}"}
  defp page(host), do: %{Plug.Test.conn(:get, "/page") | host: host}

  describe "hosts outside base_url's list" do
    test "get no session, whatever cookie they bring", %{browser: browser} do
      {_browser, _user} = sign_up(on_host(browser, "app.example.com"))
      user = Testing.get_user_by(Auth, email: "ada@example.com")
      {:ok, conn} = Controller.sign_in(page("app.example.com"), Auth, user)
      assert Controller.current_user(conn).id == user.id

      with_cookies = fn host -> Plug.Test.recycle_cookies(page(host), conn) end
      opts = FetchSession.init(auth: Auth)

      assert Controller.signed_in?(FetchSession.call(with_cookies.("app.example.com"), opts))

      evil = FetchSession.call(with_cookies.("evil.example"), opts)
      refute Controller.signed_in?(evil)
      assert Controller.current_principal(evil) == nil

      # Nor can they sign in or end the session.
      assert {:error, %{code: :invalid_origin}} =
               Controller.sign_in(page("evil.example"), Auth, user)

      assert Controller.sign_out(with_cookies.("evil.example"), Auth).resp_cookies == %{}
      assert Controller.signed_in?(FetchSession.call(with_cookies.("app.example.com"), opts))
    end

    test "links use the configured protocol, also without a proxy's word", %{browser: browser} do
      browser = on_host(browser, "app.example.com")
      {browser, _user} = sign_up(browser)
      {_browser, _conn} = post(browser, "/request-password-reset", %{email: "ada@example.com"})

      assert "https://app.example.com/auth/reset-password/" <> _ =
               assert_email(:reset_password).url
    end
  end

  test "a tenant function that returns something else is an error, not a tenant" do
    conn = Plug.Conn.put_req_header(page("app.example.com"), "x-tenant", "broken")

    assert_raise ArgumentError, ~r/must return a string or nil, got: :not_a_string/, fn ->
      FetchSession.call(conn, FetchSession.init(auth: Auth))
    end
  end

  test "field rules: length, format and number", %{browser: browser} do
    browser = on_host(browser, "app.example.com")
    user = %{email: "ada@example.com", password: "correct horse", name: "Ada"}

    for {field, bad} <- [handle: "ab", handle: "Ada!", age: 17] do
      {_browser, conn} = post(browser, "/sign-up/email", Map.put(user, field, bad))
      assert conn.status == 422
      assert Map.has_key?(json(conn)["error"]["details"]["fields"], to_string(field))
    end

    {_browser, user} = sign_up(browser, %{handle: "ada", age: 18})
    assert %{"handle" => "ada", "age" => 18} = user
  end

  describe "forms" do
    test "a multipart form is sent back to its page, without the old error", %{browser: browser} do
      browser = on_host(browser, "app.example.com")
      {_browser, _user} = sign_up(browser)

      body =
        for {name, value} <- [
              {"email", "ada@example.com"},
              {"password", "wrong"},
              {"authmk_redirect", "/home"}
            ],
            into: "",
            do: "--b\r\ncontent-disposition: form-data; name=\"#{name}\"\r\n\r\n#{value}\r\n"

      send_from = fn referer ->
        conn =
          Plug.Test.conn(:post, "/auth/sign-in/email", body <> "--b--\r\n")
          |> Map.merge(%{host: "app.example.com"})
          |> Plug.Conn.put_req_header("content-type", "multipart/form-data; boundary=b")
          |> Plug.Conn.put_req_header("origin", "https://app.example.com")
          |> Plug.Conn.put_req_header("referer", "https://app.example.com" <> referer)
          # As in a Phoenix app, whose endpoint parses the body first.
          |> Plug.Parsers.call(Plug.Parsers.init(parsers: [:urlencoded, :multipart]))
          |> Plug.forward(["sign-in", "email"], Auth, Auth.init([]))

        assert conn.status == 303
        conn |> Plug.Conn.get_resp_header("location") |> hd()
      end

      assert send_from.("/sign-in?error=old") == "/sign-in?error=invalid_credentials"

      assert send_from.("/sign-in?error=old&plan=pro") ==
               "/sign-in?plan=pro&error=invalid_credentials"
    end
  end

  test "a body of a type authmk doesn't read counts as empty", %{browser: browser} do
    browser = on_host(browser, "app.example.com")
    {browser, _user} = sign_up(browser)

    send_body = fn path, type, body ->
      Plug.Test.conn(:post, "/auth" <> path, body)
      |> Map.put(:host, "app.example.com")
      |> Plug.Conn.put_req_header("content-type", type)
      |> Plug.Conn.put_req_header("origin", "https://app.example.com")
      |> then(
        &Enum.reduce(browser.cookies, &1, fn {k, v}, c -> Plug.Test.put_req_cookie(c, k, v) end)
      )
      |> Plug.forward(String.split(path, "/", trim: true), Auth, Auth.init([]))
    end

    for type <- ["multipart/form-data; boundary=b", "application/xml", "text/plain", "nonsense"] do
      conn = send_body.("/sign-in/email", type, "email=ada@example.com")
      assert conn.status == 422, type
      assert json(conn)["error"]["code"] == "validation_failed"
    end

    # What needs no params works.
    assert send_body.("/sign-out", "text/plain", "").status == 200
  end

  describe "codes for plugins (Authmk.OTP)" do
    test "defaults: six digits, three guesses, used once" do
      ctx = Context.new(Auth.config())

      {:ok, code} = OTP.issue(ctx, "test", "ada")
      assert code =~ ~r/\A\d{6}\z/
      assert OTP.check(ctx, "test", "ada", code) == :ok
      assert OTP.verify(ctx, "test", "ada", code) == :ok
      assert {:error, %{code: :invalid_otp}} = OTP.verify(ctx, "test", "ada", code)

      # Guesses count together, whether checked or verified.
      {:ok, code} = OTP.issue(ctx, "test", "ada")
      assert {:error, %{code: :invalid_otp}} = OTP.check(ctx, "test", "ada", "wrong")
      assert {:error, %{code: :invalid_otp}} = OTP.verify(ctx, "test", "ada", nil)
      assert {:error, %{code: :too_many_attempts}} = OTP.check(ctx, "test", "ada", "wrong")
      assert {:error, %{code: :invalid_otp}} = OTP.verify(ctx, "test", "ada", code)
    end
  end

  test "a request body that breaks off keeps nothing" do
    defmodule Broken do
      def read_req_body(_state, _opts), do: {:error, :closed}
    end

    conn = %{Plug.Test.conn(:post, "/", "") | adapter: {Broken, nil}}
    assert {:error, :closed} = RawBody.read_body(conn, [])
    assert RawBody.get(conn) == nil
  end

  describe "sign-ins" do
    @describetag auth: PlainAuth

    test "bcrypt: someone who doesn't exist looks like a wrong password", %{browser: browser} do
      {_browser, _user} = sign_up(browser)

      answers =
        for email <- ["ada@example.com", "nobody@example.com"] do
          {_browser, conn} =
            post(browser, "/sign-in/email", %{email: email, password: "wrong one"})

          {conn.status, conn.resp_body}
        end

      assert [{401, body}, {401, body}] = answers
    end

    test "the audit log names failed second factors", %{browser: browser} do
      {_browser, conn} = post(browser, "/two-factor/verify-totp", %{code: "000000"})
      assert conn.status in 400..499

      assert [%{event: "sign_in.failed", metadata: %{"method" => "two-factor"}}] =
               AuditLog.list_events(PlainAuth, limit: 10).events
    end

    # The audit log then falls back to the endpoint's name.
    test "a social endpoint without a known provider has no method" do
      ctx = Context.new(PlainAuth.config())

      assert SignInMethod.of(:callback, %{ctx | params: %{provider: "github"}}) == "github"
      assert SignInMethod.of(:callback, %{ctx | params: %{}}) == nil
      assert SignInMethod.describe(:callback, %{ctx | params: nil}) == nil
      assert SignInMethod.of(:sign_out, ctx) == nil
    end

    @tag auth: BadURLAuth
    test "endpoint_base_url must return a URL", %{browser: browser} do
      log =
        capture_log(fn ->
          {_browser, conn} = post(browser, "/sign-in/social", %{provider: "github"})
          assert conn.status == 500
        end)

      assert log =~ ~s(endpoint_base_url must return a URL, got: "/auth")
    end
  end

  test "errors are exceptions too, with the message users see" do
    error = Authmk.Error.new(:invalid_credentials)

    assert_raise Authmk.Error, error.message, fn -> raise error end
    assert Authmk.Error.message_for("invalid_credentials") == error.message
    assert Authmk.Error.message_for(nil) == nil
  end

  test "a plugin's functions need the plugin" do
    assert_raise ArgumentError, ~r/Authmk.Plugins.JWT is not enabled/, fn ->
      JWT.sign_claims(Context.new(Auth.config()), %{"sub" => "ada"})
    end
  end

  # Between listing members and their users, a user may be deleted.
  test "a record that is gone is serialized as nil" do
    ctx = Context.new(Auth.config())
    assert Authmk.Serializer.user(ctx, nil) == nil
    assert Authmk.Serializer.session(ctx, nil) == nil
  end
end
