defmodule Authmk.DeliveryFailuresTest do
  # Emails and texts that fail to go out, and who gets them in tests.
  use Authmk.EmulationCase, async: true

  alias Authmk.Deliveries
  alias Authmk.Testing.Inbox

  defmodule Auth do
    use Authmk,
      otp_app: :authmk,
      repo: Authmk.Test.Repo,
      base_url: "http://localhost:4000",
      background: :inline,
      rate_limit: [enabled: false],
      plugins: [
        Authmk.Plugins.EmailPassword,
        {Authmk.Plugins.MagicLink, send_magic_link: &Inbox.deliver/2},
        {Authmk.Plugins.PhoneNumber, send_otp: &Inbox.deliver/2}
      ]

    # The mailer's answer, as the test wants it.
    @impl Authmk
    def send_reset_password(_link, _ctx), do: Process.get(:mailer).()
  end

  # Sends from a task, like production.
  defmodule TaskAuth do
    use Authmk,
      otp_app: :authmk,
      repo: Authmk.Test.Repo,
      base_url: "http://localhost:4000",
      rate_limit: [enabled: false],
      plugins: [
        Authmk.Plugins.EmailPassword,
        {Authmk.Plugins.PhoneNumber, send_otp: &__MODULE__.text/2}
      ]

    def text(message, ctx), do: Authmk.SMS.send_otp(Authmk.SMS.Test, message, ctx)
  end

  @moduletag auth: Auth

  test "a failed email is remembered by kind, never with its details", %{browser: browser} do
    {_browser, _user} = sign_up(browser)
    secret = "smtp refused ada@example.com"

    failure = fn answer ->
      Process.put(:mailer, answer)

      try do
        post(browser, "/request-password-reset", %{email: "ada@example.com"})
      rescue
        RuntimeError -> :raised
      end

      [%{name: "send_reset_password", channel: :email} = entry] = Deliveries.list(Auth)
      refute inspect(entry) =~ "ada@example.com"
      entry.failure
    end

    assert failure.(fn -> {:error, :timeout} end) == "timeout"
    assert failure.(fn -> {:error, %ArgumentError{message: secret}} end) == "ArgumentError"
    assert failure.(fn -> {:error, secret} end) == "error"
    assert failure.(fn -> raise secret end) == "RuntimeError"
  end

  test "an auth module that isn't started has no deliveries" do
    assert Deliveries.list(TaskAuth) == []
  end

  test "the inbox finds messages by email, phone number or user", %{browser: browser} do
    {_browser, _user} = sign_up(browser)
    Process.put(:mailer, fn -> :ok end)

    {_browser, _conn} = post(browser, "/sign-in/magic-link", %{email: "ada@example.com"})
    {_browser, _conn} = post(browser, "/phone-number/send-otp", %{phone_number: "+15551234567"})
    refute Inbox.empty?()

    # Not there: the others stay for later.
    assert_raise RuntimeError, ~r/no authmk message for bob@example.com within 10ms/, fn ->
      Inbox.receive!(to: "bob@example.com", timeout: 10)
    end

    assert %{phone_number: "+15551234567"} = Inbox.receive!(to: "+15551234567")
    assert %{url: _} = Inbox.receive!()
    assert Inbox.empty?()

    :ok = Inbox.deliver(%{user: %{email: "ada@example.com"}, url: "u"}, nil)
    :ok = Inbox.deliver(%{note: "for nobody"}, nil)
    assert %{url: "u"} = Inbox.receive!(to: "ada@example.com")
    assert_raise RuntimeError, fn -> Inbox.receive!(to: "ada@example.com", timeout: 0) end
    assert %{note: "for nobody"} = Inbox.receive!()
  end

  @tag auth: TaskAuth
  test "test texts reach the test from a background task", %{browser: browser} do
    {_browser, conn} = post(browser, "/phone-number/send-otp", %{phone_number: "+15551234567"})
    assert conn.status == 200
    assert_receive {:sms, "+15551234567", body}, 1000
    assert body =~ ~r/\d{6} is your .* code/
  end
end
