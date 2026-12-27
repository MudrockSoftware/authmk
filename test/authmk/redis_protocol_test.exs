defmodule Authmk.RedisProtocolTest.Auth do
  use Authmk,
    otp_app: :authmk,
    repo: Authmk.Test.Repo,
    plugins: [Authmk.Plugins.EmailPassword],
    base_url: "http://localhost:4000",
    background: :inline,
    rate_limit: [enabled: false],
    secondary_storage: {Authmk.Storage.Redis, conn: :authmk_fake_redix}

  @impl Authmk
  def send_reset_password(link, _ctx), do: send(self(), {:email, :reset_password, link})
end

defmodule Authmk.RedisProtocolTest do
  # Authmk.Storage.Redis over a real connection to a small fake server, so it
  # is tested without Redis too. redis_storage_test.exs uses the real one.
  use Authmk.EmulationCase, async: true

  alias Authmk.Storage.Redis
  alias Authmk.Test.{FakeRedis, Repo}

  @moduletag auth: Authmk.RedisProtocolTest.Auth

  setup do
    server = start_supervised!(FakeRedis)

    start_supervised!(
      {Redix, host: "127.0.0.1", port: FakeRedis.port(server), name: :authmk_fake_redix}
    )

    :ok
  end

  test "sessions live in Redis: sign up, sign out, reset the password", %{browser: browser} do
    {signed_in, _user} = sign_up(browser)
    assert Repo.aggregate("sessions", :count) == 0

    {_browser, conn} = get(signed_in, "/get-session")
    assert json(conn)["user"]["email"] == "ada@example.com"

    {_browser, conn} = post(signed_in, "/sign-out")
    assert conn.status == 200

    # The old cookie: its session is gone from Redis.
    {_browser, conn} = get(signed_in, "/get-session")
    assert json(conn) == nil

    {_browser, _conn} = post(browser, "/request-password-reset", %{email: "ada@example.com"})
    link = assert_email(:reset_password)
    reset = %{token: link.token, new_password: "new password 1"}

    {_browser, conn} = post(browser, "/reset-password", reset)
    assert json(conn) == %{"status" => true}

    {_browser, conn} = post(browser, "/reset-password", reset)
    assert json(conn)["error"]["code"] == "invalid_token"
  end

  test "values: kept, read once, deleted, expired, apart by prefix" do
    opts = [conn: :authmk_fake_redix]

    assert Redis.put(opts, "forever", "a", nil) == :ok
    assert Redis.get(opts, "forever") == "a"
    assert Redis.get([prefix: "other:"] ++ opts, "forever") == nil
    assert Redix.command!(:authmk_fake_redix, ["GET", "authmk:forever"]) == "a"

    assert Redis.delete(opts, "forever") == :ok
    assert Redis.get(opts, "forever") == nil

    assert Redis.put(opts, "once", "b", 60) == :ok
    assert Redis.get_and_delete(opts, "once") == "b"
    assert Redis.get_and_delete(opts, "once") == nil

    assert Redis.put(opts, "short", "c", 1) == :ok
    assert Redis.get(opts, "short") == "c"
    Process.sleep(1_050)
    assert Redis.get(opts, "short") == nil
  end

  # Later hits must not push the expiry back, or a steady attacker would
  # keep one window open and a steady user would never get out of it.
  test "a counter expires from its first hit" do
    opts = [conn: :authmk_fake_redix]

    assert Redis.increment(opts, "hits", 1) == 1
    Process.sleep(600)
    assert Redis.increment(opts, "hits", 1) == 2
    Process.sleep(500)
    assert Redis.increment(opts, "hits", 1) == 1
  end
end
