defmodule Authmk.Providers.RefusalsTest do
  # Providers that answer badly: an error, or a profile that names no user.
  # Nobody is signed in or signed up, whatever the provider.
  use Authmk.EmulationCase, async: true

  import ExUnit.CaptureLog

  alias Authmk.Test.{FakeProvider, Repo}

  defmodule Auth do
    use Authmk,
      otp_app: :authmk,
      repo: Authmk.Test.Repo,
      base_url: "http://localhost:4000",
      background: :inline,
      rate_limit: [enabled: false],
      social_providers:
        for(
          provider <-
            ~w(atlassian cloudflare discord dropbox figma gitlab gumroad hubspot huggingface kick linear naver notion patreon paypal polar reddit roblox spotify tiktok twitch vk wechat yandex zoom)a,
          do: {provider, client_id: "client-id", client_secret: "client-secret"}
        ),
      advanced: [http_options: [plug: {Req.Test, __MODULE__}]]
  end

  @moduletag auth: Auth

  # Signs in with the provider and returns where the callback redirects.
  defp callback(browser, provider, fake) do
    FakeProvider.stub(Auth, fake)

    {browser, conn} =
      post(browser, "/sign-in/social", %{provider: provider, callback_url: "/done"})

    {browser, conn} =
      get(browser, "/callback/#{provider}", FakeProvider.approve(json(conn)["url"]))

    {browser, redirected_to(conn)}
  end

  defp answer(status \\ 200, body), do: fn _conn -> {status, body} end

  defp assert_refused(browser, provider, fake) do
    {{browser, location}, _log} = with_log(fn -> callback(browser, provider, fake) end)

    assert location =~ "error=unable_to_get_user_info", "#{provider}: #{location}"
    assert Repo.aggregate("users", :count) == 0
    assert Repo.aggregate("accounts", :count) == 0

    {_browser, conn} = get(browser, "/get-session")
    assert json(conn) == nil
  end

  # The user info path, and an answer shaped like the provider's but with no
  # user id in it.
  @no_id [
    atlassian: {"/me", %{"email" => "ada@example.com"}},
    cloudflare:
      {"/client/v4/user", %{"success" => true, "result" => %{"email" => "a@b.example"}}},
    discord: {"/api/users/@me", %{"email" => "ada@example.com"}},
    dropbox: {"/2/users/get_current_account", %{"email" => "ada@example.com"}},
    figma: {"/v1/me", %{"email" => "ada@example.com"}},
    gitlab: {"/api/v4/user", %{"email" => "ada@example.com", "state" => "active"}},
    gumroad: {"/v2/user", %{"success" => true, "user" => %{"email" => "ada@example.com"}}},
    hubspot: {"/oauth/v1/access-tokens/*", %{"user" => "ada@example.com"}},
    huggingface: {"/oauth/userinfo", %{"email" => "ada@example.com"}},
    kick: {"/public/v1/users", %{"data" => [%{"email" => "ada@example.com"}]}},
    linear: {"/graphql", %{"data" => %{"viewer" => %{"email" => "ada@example.com"}}}},
    naver: {"/v1/nid/me", %{"resultcode" => "00", "response" => %{"email" => "a@b.example"}}},
    notion: {"/v1/users/me", %{"bot" => %{"owner" => %{"user" => %{"name" => "Ada"}}}}},
    patreon: {"/api/oauth2/v2/identity", %{"data" => %{"id" => nil, "attributes" => %{}}}},
    paypal: {"/v1/identity/oauth2/userinfo", %{"email" => "ada@example.com"}},
    polar: {"/v1/oauth2/userinfo", %{"email" => "ada@example.com"}},
    reddit: {"/api/v1/me", %{"name" => "ada"}},
    roblox: {"/oauth/v1/userinfo", %{"nickname" => "ada"}},
    spotify: {"/v1/me", %{"email" => "ada@example.com"}},
    tiktok: {"/v2/user/info/", %{"data" => %{"user" => %{"username" => "ada"}}}},
    vk: {"/oauth2/user_info", %{"user" => %{"email" => "ada@example.com"}}},
    yandex: {"/info", %{"default_email" => "ada@example.com"}},
    zoom: {"/v2/users/me", %{"email" => "ada@example.com"}}
  ]

  for {provider, {path, profile}} <- @no_id do
    test "#{provider}: a profile without a user id is refused", %{browser: browser} do
      routes = %{unquote(path) => answer(unquote(Macro.escape(profile)))}
      assert_refused(browser, unquote(provider), routes: routes)
    end

    test "#{provider}: an error from the user info endpoint is refused", %{browser: browser} do
      routes = %{unquote(path) => answer(503, %{"error" => "unavailable"})}
      assert_refused(browser, unquote(provider), routes: routes)
    end
  end

  test "twitch: an ID token without a subject is refused", %{browser: browser} do
    now = System.system_time(:second)

    claims = %{
      "iss" => "https://id.twitch.tv/oauth2",
      "aud" => "client-id",
      "email" => "ada@example.com",
      "email_verified" => true,
      "iat" => now,
      "exp" => now + 600
    }

    assert_refused(browser, :twitch, FakeProvider.signed_id_token(claims, "/oauth2/keys"))
  end

  test "a token that isn't one gets the error redirect, not a crash", %{browser: browser} do
    paths = [
      spotify: "/api/token",
      notion: "/v1/oauth/token",
      hubspot: "/oauth/v1/token",
      yandex: "/token"
    ]

    for {provider, path} <- paths,
        token <- [nil, "", 1, ["x"]] do
      fake = [routes: %{path => answer(%{"access_token" => token})}]
      {{_browser, location}, _log} = with_log(fn -> callback(browser, provider, fake) end)

      assert location =~ "error=invalid_code", "#{provider} #{inspect(token)}: #{location}"
    end

    assert Repo.aggregate("users", :count) == 0
  end

  # An account can lose its stored token, or never have had one.
  test "account info without a stored token is an error, not a crash", %{browser: browser} do
    signed_in = %{
      spotify: {"/v1/me", %{"id" => "1", "email" => "spotify@example.com"}},
      notion:
        {"/v1/users/me",
         %{
           "bot" => %{
             "owner" => %{
               "user" => %{"id" => "1", "person" => %{"email" => "notion@example.com"}}
             }
           }
         }},
      hubspot: {"/oauth/v1/access-tokens/*", %{"user_id" => 1, "user" => "hubspot@example.com"}},
      yandex: {"/info", %{"id" => "1", "default_email" => "yandex@example.com"}},
      linear:
        {"/graphql", %{"data" => %{"viewer" => %{"id" => "1", "email" => "linear@example.com"}}}}
    }

    for {provider, {path, profile}} <- signed_in do
      {browser, "/done"} = callback(browser, provider, routes: %{path => answer(profile)})
      {browser, conn} = get(browser, "/list-accounts")
      [%{"id" => account_id}] = json(conn)

      {_browser, conn} = get(browser, "/account-info", %{account_id: account_id})
      assert conn.status == 200, "#{provider}: #{conn.resp_body}"

      Repo.update_all("accounts", set: [access_token: nil])
      {_browser, conn} = get(browser, "/account-info", %{account_id: account_id})
      assert conn.status == 502, "#{provider}: #{conn.status}"
      assert json(conn)["error"]["code"] == "unable_to_get_user_info"
    end
  end

  test "paypal: an unreadable ID token doesn't vouch for the profile", %{browser: browser} do
    profile = %{"user_id" => "P-1", "email" => "ada@example.com"}
    routes = %{"/v1/identity/oauth2/userinfo" => profile}

    assert_refused(browser, :paypal, routes: routes, id_token: "not-a-token")
  end

  test "notion: a workspace token without a person is refused", %{browser: browser} do
    routes = %{"/v1/users/me" => %{"bot" => %{"owner" => %{"workspace" => true}}}}
    assert_refused(browser, :notion, routes: routes)
  end

  describe "wechat" do
    @tokens %{"access_token" => "access", "openid" => "open-id", "expires_in" => 7200}

    defp wechat(profile) do
      [
        routes: %{
          "/sns/oauth2/access_token" => answer(JSON.encode!(@tokens)),
          "/sns/userinfo" => answer(profile)
        }
      ]
    end

    test "an error in place of the profile is refused", %{browser: browser} do
      assert_refused(browser, :wechat, wechat(~s({"errcode":40003,"errmsg":"invalid openid"})))
    end

    test "an answer that isn't JSON is refused", %{browser: browser} do
      assert_refused(browser, :wechat, wechat("<html>busy</html>"))
    end

    test "JSON labeled as JSON signs in too", %{browser: browser} do
      {browser, location} =
        callback(browser, :wechat, wechat(%{"openid" => "open-id", "nickname" => "Ada"}))

      assert location == "/done"
      {_browser, conn} = get(browser, "/get-session")
      assert json(conn)["user"]["name"] == "Ada"
    end
  end

  describe "profiles with parts missing" do
    defp signed_in_user(browser, provider, routes) do
      {browser, location} = callback(browser, provider, routes: routes)
      assert location == "/done"
      {_browser, conn} = get(browser, "/get-session")
      json(conn)["user"]
    end

    test "vk: without a name, the email's local part stands in", %{browser: browser} do
      profile = %{"user" => %{"user_id" => 7, "email" => "ada@example.com"}}
      user = signed_in_user(browser, :vk, %{"/oauth2/user_info" => answer(profile)})

      assert user["name"] == "ada"
      assert user["image"] == nil
    end

    test "yandex: an empty avatar gives no image", %{browser: browser} do
      info = %{
        "id" => "y-1",
        "default_email" => "ada@example.com",
        "display_name" => "Ada",
        "is_avatar_empty" => true,
        "default_avatar_id" => "0/0-0"
      }

      user = signed_in_user(browser, :yandex, %{"/info" => answer(info)})

      assert user["name"] == "Ada"
      assert user["image"] == nil
    end
  end
end
