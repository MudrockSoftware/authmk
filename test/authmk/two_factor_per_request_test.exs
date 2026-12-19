defmodule Authmk.TwoFactorPerRequestTest do
  # TwoFactor for apps that serve several tenants: the app's sign-in data
  # survives the second step, and the issuer and trusted-device lifetime
  # can depend on the request.
  use Authmk.EmulationCase, async: true

  alias Authmk.Context

  # Keeps the request's "x-tenant" header as sign-in data, as an app keeps
  # its own state about a sign-in (the tenant, "remember me", ...).
  defmodule KeepTenant do
    use Authmk.Plugin

    @impl true
    def init(opts), do: opts

    @impl true
    def sign_in_challenge(_user, _remember_me, %Context{conn: conn} = ctx) do
      case Plug.Conn.get_req_header(conn, "x-tenant") do
        [tenant] -> {:cont, Context.put_sign_in_data(ctx, "tenant", tenant)}
        [] -> {:cont, ctx}
      end
    end
  end

  defmodule Auth do
    use Authmk,
      otp_app: :authmk,
      repo: Authmk.Test.Repo,
      base_url: "http://localhost:4000",
      background: :inline,
      rate_limit: [enabled: false],
      app_name: "Acme",
      plugins: [
        Authmk.Plugins.EmailPassword,
        # Before TwoFactor: plugins' hooks run in order.
        Authmk.TwoFactorPerRequestTest.KeepTenant,
        {Authmk.Plugins.TwoFactor,
         issuer: &__MODULE__.issuer/1, trust_device_days: &__MODULE__.trust_days/1}
      ]

    def issuer(ctx), do: "Acme " <> (header(ctx) || "main")

    def trust_days(ctx), do: if(header(ctx) == "short", do: 1, else: 30)

    defp header(%Context{conn: conn}),
      do: conn |> Plug.Conn.get_req_header("x-tenant") |> List.first()

    @impl Authmk
    def database_hook(:after_create, :session, _session, ctx) do
      send(self(), {:session_sign_in_data, Context.sign_in_data(ctx)})
      :ok
    end

    def database_hook(_event, _model, data, _ctx), do: {:ok, data}
  end

  @moduletag auth: Auth

  @password "correct horse"

  defp secret(uri),
    do:
      uri
      |> URI.parse()
      |> Map.fetch!(:query)
      |> URI.decode_query()
      |> Map.fetch!("secret")
      |> Base.decode32!(padding: false)

  defp code(secret, periods \\ 0),
    do: NimbleTOTP.verification_code(secret, time: System.os_time(:second) - periods * 30)

  defp with_tenant(browser, tenant), do: %{browser | headers: [{"x-tenant", tenant}]}

  # Signs up, turns 2FA on, signs out: the secret and the otpauth URI.
  defp sign_up_with_two_factor(browser) do
    {browser, _user} = sign_up(browser)
    {browser, conn} = post(browser, "/two-factor/enable", %{password: @password})
    %{"totp_uri" => uri, "backup_codes" => codes} = json(conn)
    send(self(), {:backup_codes, codes})
    {browser, _conn} = post(browser, "/two-factor/verify-totp", %{code: code(secret(uri), 1)})
    {browser, _conn} = post(browser, "/sign-out")
    {browser, secret(uri), uri}
  end

  test "the app's sign-in data survives the second step", %{browser: browser} do
    {browser, secret, _uri} = sign_up_with_two_factor(browser)
    assert_received {:session_sign_in_data, %{}}

    {browser, conn} =
      browser
      |> with_tenant("globex")
      |> post("/sign-in/email", %{email: "ada@example.com", password: @password})

    assert json(conn)["two_factor_redirect"] == true
    refute_received {:session_sign_in_data, _data}

    # A later request, without the header: the data came with the challenge.
    browser = %{browser | headers: []}
    {_browser, conn} = post(browser, "/two-factor/verify-totp", %{code: code(secret)})
    assert json(conn)["user"]["email"] == "ada@example.com"
    assert_received {:session_sign_in_data, %{"tenant" => "globex"}}
  end

  test "sign-in data is there on the same request without a second factor", %{browser: browser} do
    {browser, _user} = sign_up(browser)
    {browser, _conn} = post(browser, "/sign-out")

    {_browser, conn} =
      browser
      |> with_tenant("initech")
      |> post("/sign-in/email", %{email: "ada@example.com", password: @password})

    assert json(conn)["user"]
    assert_received {:session_sign_in_data, %{"tenant" => "initech"}}
  end

  test "sign-in data must be JSON" do
    ctx = %Context{}
    assert Context.sign_in_data(ctx) == %{}

    assert Context.sign_in_data(Context.put_sign_in_data(ctx, "n", [1, true])) == %{
             "n" => [1, true]
           }

    assert_raise Protocol.UndefinedError, fn -> Context.put_sign_in_data(ctx, "pid", self()) end
  end

  test "the issuer can depend on the request", %{browser: browser} do
    {_browser, _secret, uri} = browser |> with_tenant("globex") |> sign_up_with_two_factor()
    assert uri =~ "otpauth://totp/Acme%20globex:ada@example.com?"
    assert uri =~ "issuer=Acme%20globex"
  end

  test "so can how long a browser stays trusted", %{browser: browser} do
    {browser, secret, _uri} = sign_up_with_two_factor(browser)

    assert_received {:backup_codes, [backup | _]}

    # An authenticator code, then a backup code: each works once.
    for {tenant, days, path, code} <- [
          {"short", 1, "/two-factor/verify-totp", code(secret)},
          {"long", 30, "/two-factor/verify-backup-code", backup}
        ] do
      {tenant_browser, _conn} =
        browser
        |> with_tenant(tenant)
        |> post("/sign-in/email", %{email: "ada@example.com", password: @password})

      {_browser, conn} = post(tenant_browser, path, %{code: code, trust_device: true})

      assert %{max_age: max_age} = conn.resp_cookies["authmk.trust_device"]
      assert max_age == days * 86_400
    end
  end
end
