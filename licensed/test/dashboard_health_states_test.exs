defmodule Authmk.DashboardHealthStatesTest do
  # The health checks' other answers: things that work, storage and queues
  # that don't, and providers that are down.
  use Authmk.EmulationCase, async: true

  import Authmk.Test.DashboardHelpers

  alias Authmk.{Context, Store, Testing}
  alias Authmk.Plugins.{Organization, SCIM}
  alias Authmk.Test.{Browser, Repo}

  defmodule Fixtures do
    @moduledoc false

    # A client secret that is a JWT, as Apple's are.
    def jwt(claims) do
      [~s({"alg":"ES256"}), JSON.encode!(claims), "signature"]
      |> Enum.map_join(".", &Base.url_encode64(&1, padding: false))
    end

    def expires_in(seconds), do: jwt(%{exp: System.os_time(:second) + seconds})
  end

  defmodule LossyStorage do
    @moduledoc false
    # Takes everything, keeps nothing: a cache with no memory left.
    @behaviour Authmk.Storage

    @impl true
    def get(_opts, _key), do: nil
    @impl true
    def get_and_delete(_opts, _key), do: nil
    @impl true
    def put(_opts, _key, _value, _ttl), do: :ok
    @impl true
    def delete(_opts, _key), do: :ok
    @impl true
    def increment(_opts, _key, _ttl), do: 1
  end

  defmodule FailoverStorage do
    @moduledoc false
    # A cache in the test process. After `fail_over/0` it only reads, like a
    # Redis replica, whose writes raise.
    @behaviour Authmk.Storage

    def fail_over, do: Process.put(:read_only, true)

    @impl true
    def get(_opts, key), do: Process.get({:cache, key})

    @impl true
    def get_and_delete(_opts, key) do
      writable!()
      Process.delete({:cache, key})
    end

    @impl true
    def put(_opts, key, value, _ttl) do
      writable!()
      Process.put({:cache, key}, value)
      :ok
    end

    @impl true
    def delete(_opts, key) do
      writable!()
      Process.delete({:cache, key})
      :ok
    end

    @impl true
    def increment(opts, key, ttl) do
      count = String.to_integer(Process.get({:cache, key}, "0")) + 1
      :ok = put(opts, key, Integer.to_string(count), ttl)
      count
    end

    defp writable!, do: if(Process.get(:read_only), do: raise("READONLY"))
  end

  defmodule NoTokenEndpoint do
    @moduledoc false
    # Signs in with ID tokens alone, so it has no token endpoint.
    use Authmk.OAuth.Provider

    @impl true
    def config, do: [name: "Kiosk", authorize_url: "https://kiosk.example/authorize"]

    @impl true
    def map_profile(profile, _tokens), do: %{id: profile["sub"], email: profile["email"]}
  end

  defmodule WorkingAuth do
    alias Authmk.DashboardHealthStatesTest.Fixtures

    use Authmk,
      otp_app: :authmk,
      repo: Authmk.Test.Repo,
      base_url: "http://localhost:4000",
      background: :task,
      rate_limit: [enabled: false],
      email_verification: [send_on_sign_up: true],
      social_providers: [
        apple: [client_id: "apple-id", client_secret: Fixtures.expires_in(90 * 86_400)],
        # Counted from when this file loads: 59 minutes spare for a slow suite.
        gitlab: [client_id: "gitlab-id", client_secret: Fixtures.expires_in(5 * 3600 + 59 * 60)]
      ],
      plugins: [
        Authmk.Plugins.EmailPassword,
        Authmk.Plugins.Admin,
        Authmk.Plugins.AuditLog,
        Authmk.Plugins.Organization,
        Authmk.Plugins.SCIM,
        {Authmk.Plugins.PhoneNumber, send_otp: &__MODULE__.send_sms/2},
        {Authmk.Plugins.Stripe,
         api_key: "sk_test",
         webhook_secret: "whsec_test",
         plans: [[name: "pro", id: "price_pro", amount: 2_000, currency: "usd"]]}
      ]

    @impl Authmk
    def send_verification_email(_data, _ctx), do: :ok

    # The mail server is down for this one address only.
    @impl Authmk
    def send_reset_password(%{user: %{email: "down@example.com"}}, _ctx), do: {:error, :smtp_down}
    def send_reset_password(_data, _ctx), do: :ok

    def send_sms(_data, _ctx), do: :ok
  end

  defmodule LossyAuth do
    use Authmk,
      otp_app: :authmk,
      repo: Authmk.Test.Repo,
      base_url: "http://localhost:4000",
      background: {:oban, name: Authmk.DashboardHealthStatesTest.Oban},
      rate_limit: [enabled: false],
      secondary_storage: Authmk.DashboardHealthStatesTest.LossyStorage,
      session: [store_in_database: true],
      plugins: [Authmk.Plugins.EmailPassword, Authmk.Plugins.Admin]
  end

  defmodule ProvidersAuth do
    use Authmk,
      otp_app: :authmk,
      repo: Authmk.Test.Repo,
      base_url: "http://localhost:4000",
      background: :inline,
      rate_limit: [enabled: false],
      advanced: [http_options: [plug: {Req.Test, __MODULE__}]],
      secondary_storage: Authmk.DashboardHealthStatesTest.FailoverStorage,
      session: [store_in_database: true],
      social_providers: [
        # A public client: no secret, so none that expires.
        kiosk: [provider: Authmk.DashboardHealthStatesTest.NoTokenEndpoint, client_id: "kiosk"],
        github: [client_id: "github-id", client_secret: "github-secret"],
        gitlab: [client_id: "gitlab-id", client_secret: "gitlab-secret"],
        acme: [
          provider: Authmk.OAuth.Providers.Generic,
          client_id: "acme-id",
          client_secret: "acme-secret",
          discovery_url: "https://id.acme.example/.well-known/openid-configuration"
        ]
      ],
      plugins: [Authmk.Plugins.EmailPassword, Authmk.Plugins.Admin]
  end

  defmodule ObanTables do
    use Ecto.Migration
    def up, do: Oban.Migrations.up()
    def down, do: Oban.Migrations.down()
  end

  @moduletag :capture_log

  setup %{auth: auth} do
    %{admin: Testing.create_user(auth, email: "admin@example.com", role: "admin")}
  end

  defp checks(auth, admin, query \\ "") do
    {200, %{"checks" => checks}} = get_json(auth, "health" <> query, admin)
    Map.new(checks, &{&1["name"], &1})
  end

  # Deliveries run in tasks here: ask until `name` has an answer.
  defp delivery(admin, name, status, attempts \\ 100) do
    case checks(WorkingAuth, admin)[name] do
      %{"status" => ^status} = check -> check
      other when attempts == 0 -> flunk("#{name} is #{inspect(other)}")
      _not_yet -> Process.sleep(10) && delivery(admin, name, status, attempts - 1)
    end
  end

  describe "an app whose parts work" do
    @describetag auth: WorkingAuth

    test "secrets that are still valid, plans with prices, supervised jobs", %{admin: admin} do
      checks = checks(WorkingAuth, admin)

      assert %{"status" => "ok", "message" => "Valid for 89 days." <> _, "expires_at" => _} =
               checks["apple client secret"]

      assert %{"status" => "warning", "message" => "Expires in 5 hours."} =
               checks["gitlab client secret"]

      assert %{"status" => "ok", "message" => "Run in supervised tasks."} =
               checks["Background jobs"]

      assert %{"status" => "ok"} = checks["Audit log"]
      assert %{"status" => "ok"} = checks["stripe plans"]
      assert %{"status" => "unknown"} = checks["stripe webhooks"]
      refute checks["Secondary storage"]
    end

    test "emails and texts: sent, failed, and sent again since", %{admin: admin} do
      {browser, _user} = sign_up(Browser.new(WorkingAuth))
      Testing.create_user(WorkingAuth, email: "down@example.com", password: "correct horse")

      assert %{"area" => "Email", "message" => "Last handed to the sender just now."} =
               delivery(admin, "send_verification_email", "ok")

      reset = fn email ->
        {_browser, conn} =
          Browser.post(Browser.new(WorkingAuth), "/request-password-reset", %{email: email})

        assert conn.status == 200
      end

      reset.("down@example.com")
      assert delivery(admin, "send_reset_password", "failing")["message"] =~ "(smtp_down)"
      reset.("ada@example.com")
      assert delivery(admin, "send_reset_password", "ok")
      reset.("down@example.com")
      assert delivery(admin, "send_reset_password", "failing")

      {_browser, conn} =
        Browser.post(browser, "/phone-number/send-otp", %{phone_number: "+14155550100"})

      assert conn.status == 200

      assert %{"area" => "SMS"} = delivery(admin, "Authmk.Plugins.PhoneNumber send_otp", "ok")
    end

    test "directories: synced, silent and turned off", %{admin: admin} do
      {:ok, acme} =
        Organization.create_organization(WorkingAuth, %{name: "Acme", slug: "acme"}, admin.id)

      ctx = Context.new(WorkingAuth.config())
      now = DateTime.utc_now()

      for {name, attrs} <- [
            {"Okta", %{last_used_at: DateTime.add(now, -3 * 86_400)}},
            {"Entra", %{last_used_at: DateTime.add(now, -3 * 3600)}},
            {"Jump", %{last_used_at: DateTime.add(now, -5 * 60)}},
            {"Old", %{status: "disabled"}},
            {"New", %{}}
          ] do
        {:ok, connection} =
          SCIM.create_connection(WorkingAuth, organization_id: to_string(acme.id), name: name)

        row = Store.get_by(ctx, :scim_connection, id: connection.id)
        {:ok, _row} = Store.update(ctx, :scim_connection, row, attrs)
      end

      checks = checks(WorkingAuth, admin)

      assert %{"status" => "ok", "message" => "Last synced 3 days ago."} = checks["SCIM: Okta"]
      assert %{"status" => "ok", "message" => "Last synced 3 hours ago."} = checks["SCIM: Entra"]
      assert %{"status" => "ok", "message" => "Last synced 5 minutes ago."} = checks["SCIM: Jump"]
      assert %{"status" => "ok", "message" => "Turned off (disabled)."} = checks["SCIM: Old"]
      assert %{"status" => "warning"} = checks["SCIM: New"]
    end

    test "only GET, and nothing below it", %{admin: admin} do
      assert {404, %{"error" => %{"code" => "not_found"}}} =
               post_json(WorkingAuth, "health", admin)

      assert {404, _} = get_json(WorkingAuth, "health/more", admin)
    end
  end

  describe "storage that forgets, and Oban" do
    @describetag auth: LossyAuth

    test "both are failing until Oban runs", %{admin: admin} do
      checks = checks(LossyAuth, admin)

      assert %{"status" => "failing", "message" => "It lost what it was given."} =
               checks["Secondary storage"]

      assert %{"status" => "failing", "message" => "Oban isn't running" <> _} = checks["Oban"]
    end

    # Oban's migrations and engines differ by database; SQLite is enough here.
    if Repo.__adapter__() != Ecto.Adapters.SQLite3, do: @tag(skip: "SQLite's Oban engine only")

    test "jobs that gave up lately are a warning", %{admin: admin, repo: repo} do
      Ecto.Migrator.run(Repo, [{2, ObanTables}], :up, all: true, dynamic_repo: repo, log: false)

      # From the test process: Oban checks its tables as it starts, through
      # this test's own repo.
      {:ok, oban} =
        Oban.start_link(
          name: Authmk.DashboardHealthStatesTest.Oban,
          repo: Repo,
          engine: Oban.Engines.Lite,
          prefix: false,
          get_dynamic_repo: fn -> repo end,
          testing: :manual
        )

      on_exit(fn -> if Process.alive?(oban), do: Supervisor.stop(oban) end)

      assert %{"status" => "ok", "message" => "Running."} = checks(LossyAuth, admin)["Oban"]

      now = DateTime.utc_now()

      for days <- [1, 30] do
        Repo.insert!(%Oban.Job{
          worker: "Authmk.Background.ObanWorker",
          queue: "default",
          args: %{},
          state: "discarded",
          discarded_at: DateTime.add(now, -days * 86_400)
        })
      end

      assert %{"status" => "warning", "message" => "1 jobs gave up in the last week."} =
               checks(LossyAuth, admin)["Oban"]
    end
  end

  describe "providers" do
    @describetag auth: ProvidersAuth

    test "down, without discovery, or answering something else", %{admin: admin} do
      Req.Test.stub(ProvidersAuth, fn conn ->
        case conn.host do
          "github.com" -> Req.Test.transport_error(conn, :econnrefused)
          "gitlab.com" -> conn |> Plug.Conn.put_status(400) |> Req.Test.json(%{"oops" => 1})
          "id.acme.example" -> Plug.Conn.send_resp(conn, 500, "")
        end
      end)

      checks = checks(ProvidersAuth, admin, "?network=true")

      assert %{"status" => "failing", "message" => "It can't be reached."} = checks["github"]
      assert %{"status" => "ok"} = checks["gitlab"]

      assert %{"status" => "failing", "message" => "Its discovery document can't be read."} =
               checks["acme"]

      assert %{"status" => "unknown", "message" => "It has no token endpoint to ask."} =
               checks["kiosk"]

      refute checks["kiosk client secret"]
    end

    test "secondary storage that stops taking writes is failing, not a crash", %{admin: admin} do
      assert %{"status" => "ok"} = checks(ProvidersAuth, admin)["Secondary storage"]

      conn = Plug.Test.conn(:get, "/admin/api/health") |> Testing.sign_in(ProvidersAuth, admin)
      FailoverStorage.fail_over()

      conn =
        Plug.forward(
          conn,
          ["api", "health"],
          Authmk.Dashboard,
          Authmk.Dashboard.init(auth: ProvidersAuth)
        )

      assert conn.status == 200

      assert %{"status" => "failing", "message" => "It can't be reached (RuntimeError)."} =
               conn.resp_body
               |> JSON.decode!()
               |> Map.fetch!("checks")
               |> Enum.find(&(&1["name"] == "Secondary storage"))
    end
  end
end
