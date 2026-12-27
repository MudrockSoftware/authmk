defmodule Authmk.CaptchaTest do
  use Authmk.EmulationCase, async: true

  alias Authmk.Test.{Browser, Repo}

  for provider <- [:turnstile, :recaptcha, :hcaptcha, :captchafox] do
    module = Module.concat(__MODULE__, Macro.camelize(Atom.to_string(provider)))

    defmodule module do
      use Authmk,
        otp_app: :authmk,
        repo: Authmk.Test.Repo,
        base_url: "http://localhost:4000",
        background: :inline,
        rate_limit: [enabled: false],
        plugins: [
          Authmk.Plugins.EmailPassword,
          {Authmk.Plugins.Captcha,
           provider: provider, secret_key: "captcha-secret", site_key: "site-key"}
        ],
        advanced: [http_options: [plug: {Req.Test, __MODULE__}]]
    end
  end

  defmodule PerTenant do
    use Authmk,
      otp_app: :authmk,
      repo: Authmk.Test.Repo,
      base_url: "http://localhost:4000",
      background: :inline,
      rate_limit: [enabled: false],
      tenant: &__MODULE__.tenant/1,
      plugins: [
        Authmk.Plugins.EmailPassword,
        {Authmk.Plugins.Captcha,
         provider: &__MODULE__.provider/1, secret_key: &__MODULE__.secret_key/1}
      ],
      advanced: [http_options: [plug: {Req.Test, __MODULE__}]]

    def tenant(conn), do: conn |> Plug.Conn.get_req_header("x-tenant") |> List.first()

    def provider(%{tenant: "acme"}), do: :hcaptcha
    def provider(_ctx), do: :turnstile

    def secret_key(%{tenant: "acme"}), do: "acme-secret"
    def secret_key(%{tenant: "globex"}), do: "globex-secret"
    # Tenants without a captcha.
    def secret_key(_ctx), do: nil
  end

  @moduletag auth: __MODULE__.Turnstile

  @hosts %{
    turnstile: {"challenges.cloudflare.com", "/turnstile/v0/siteverify"},
    recaptcha: {"www.google.com", "/recaptcha/api/siteverify"},
    hcaptcha: {"api.hcaptcha.com", "/siteverify"},
    captchafox: {"api.captchafox.com", "/siteverify"}
  }

  @user %{email: "ada@example.com", password: "correct horse", name: "Ada"}

  # Plays the provider: "good" solves it, anything else doesn't.
  defp stub(auth, provider, answer \\ nil) do
    test = self()
    {host, path} = @hosts[provider]

    Req.Test.stub(auth, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      form = URI.decode_query(body)
      send(test, {:verified, conn.host, conn.request_path, form})
      assert {conn.host, conn.request_path} == {host, path}
      Req.Test.json(conn, answer || %{"success" => form["response"] == "good"})
    end)
  end

  defp sign_up_with(auth, token) do
    browser = %{
      Browser.new(auth)
      | headers: if(token, do: [{"x-captcha-response", token}], else: [])
    }

    post(browser, "/sign-up/email", @user)
  end

  for provider <- [:turnstile, :recaptcha, :hcaptcha, :captchafox] do
    @tag auth: Module.concat(__MODULE__, Macro.camelize(Atom.to_string(provider)))
    test "#{provider}: solved, failed, missing", %{auth: auth} do
      stub(auth, unquote(provider))

      {_browser, conn} = sign_up_with(auth, "bad")
      assert json(conn)["error"]["code"] == "captcha_failed"

      {_browser, conn} = sign_up_with(auth, nil)
      assert json(conn)["error"]["code"] == "captcha_required"

      {_browser, conn} = sign_up_with(auth, "good")
      assert json(conn)["user"]["email"] == "ada@example.com"

      assert_received {:verified, _host, _path,
                       %{
                         "secret" => "captcha-secret",
                         "response" => "good",
                         "remoteip" => "127.0.0.1",
                         "sitekey" => "site-key"
                       }}
    end
  end

  @tag auth: __MODULE__.Recaptcha
  test "reCAPTCHA v3 scores below the threshold are refused", %{auth: auth} do
    stub(auth, :recaptcha, %{"success" => true, "score" => 0.3})
    {_browser, conn} = sign_up_with(auth, "good")
    assert json(conn)["error"]["code"] == "captcha_failed"

    stub(auth, :recaptcha, %{"success" => true, "score" => 0.9})
    {_browser, conn} = sign_up_with(auth, "good")
    assert json(conn)["user"]
  end

  test "a plain HTML form sends the widget's own field", %{auth: auth} do
    stub(auth, :turnstile)

    {_browser, conn} =
      auth
      |> Browser.new()
      |> post_form("/sign-up/email", Map.put(@user, "cf-turnstile-response", "bad"))

    assert json(conn)["error"]["code"] == "captcha_failed"

    {_browser, conn} =
      auth
      |> Browser.new()
      |> post_form("/sign-up/email", Map.put(@user, "cf-turnstile-response", "good"))

    assert json(conn)["user"]["email"] == "ada@example.com"
  end

  @tag auth: __MODULE__.Hcaptcha
  test "or the generic captcha_response field", %{auth: auth} do
    stub(auth, :hcaptcha)

    {_browser, conn} =
      auth
      |> Browser.new()
      |> post_form("/sign-up/email", Map.put(@user, "captcha_response", "good"))

    assert json(conn)["user"]
  end

  @tag auth: __MODULE__.PerTenant
  test "each tenant can have its own provider and keys, or none", %{auth: auth} do
    stub(auth, :hcaptcha)
    acme = %{Browser.new(auth) | headers: [{"x-tenant", "acme"}, {"x-captcha-response", "good"}]}
    {_browser, conn} = post(acme, "/sign-up/email", @user)
    assert json(conn)["user"]
    assert_received {:verified, "api.hcaptcha.com", _path, %{"secret" => "acme-secret"}}

    stub(auth, :turnstile)
    globex = %{Browser.new(auth) | headers: [{"x-tenant", "globex"}]}
    {_browser, conn} = post(globex, "/sign-up/email", %{@user | email: "grace@example.com"})
    assert json(conn)["error"]["code"] == "captcha_required"

    other = %{Browser.new(auth) | headers: [{"x-tenant", "initech"}]}
    {_browser, conn} = post(other, "/sign-up/email", %{@user | email: "linus@example.com"})
    assert json(conn)["user"]
    refute_received {:verified, _host, _path, _form}
  end

  test "an unreachable provider lets nobody through", %{auth: auth} do
    Req.Test.stub(auth, &Plug.Conn.send_resp(&1, 500, "down"))
    {_browser, conn} = sign_up_with(auth, "good")
    assert conn.status == 503
    assert json(conn)["error"]["code"] == "captcha_unavailable"
    assert Repo.aggregate("users", :count) == 0
  end

  test "endpoints that aren't listed need no captcha", %{auth: auth} do
    stub(auth, :turnstile)
    {browser, _conn} = sign_up_with(auth, "good")
    {_browser, conn} = get(browser, "/get-session")
    assert json(conn)["user"]
  end
end
