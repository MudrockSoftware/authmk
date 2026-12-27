defmodule Authmk.SecurityPluginTest do
  use Authmk.EmulationCase, async: true

  alias Authmk.Plugins.Security
  alias Authmk.Plugins.Security.ProofOfWork
  alias Authmk.Test.{Browser, Repo}

  defmodule Auth do
    use Authmk,
      otp_app: :authmk,
      repo: Authmk.Test.Repo,
      base_url: "http://localhost:4000",
      background: :inline,
      rate_limit: [enabled: false],
      advanced: [ip_address_headers: ["x-forwarded-for"]],
      plugins: [
        Authmk.Plugins.EmailPassword,
        {Authmk.Plugins.Security,
         credential_stuffing: [max_accounts: 3, max_failures: 10],
         sign_up_limit: [max: 2, window: 3600],
         velocity: [list_sessions: [max: 2, window: 60]],
         email: [check_mx: true, resolve_mx: &__MODULE__.mx/1],
         geo_lookup: &__MODULE__.geo/1,
         geo_blocking: [blocked_countries: ["KP"]],
         impossible_travel: [action: :block],
         blocked_ips: ["203.0.113.0/24"],
         block_bots: true,
         on_event: &__MODULE__.event/2}
      ]

    def mx("no-mail.example"), do: :error
    def mx(_domain), do: {:ok, ["mx.example"]}

    def geo("10.0.0.1"), do: {:ok, %{country: "DE", latitude: 52.52, longitude: 13.40}}
    def geo("10.0.0.2"), do: {:ok, %{country: "US", latitude: 40.71, longitude: -74.0}}
    def geo("10.0.0.3"), do: {:ok, %{country: "KP", latitude: 39.03, longitude: 125.75}}
    def geo(_ip), do: :error

    def event(event, _ctx), do: send(self(), {:security, event.type})
  end

  defmodule PowAuth do
    use Authmk,
      otp_app: :authmk,
      repo: Authmk.Test.Repo,
      base_url: "http://localhost:4000",
      background: :inline,
      rate_limit: [enabled: false],
      plugins: [
        Authmk.Plugins.EmailPassword,
        {Authmk.Plugins.Security,
         proof_of_work: [endpoints: [:sign_up_email], difficulty: 8],
         email: [unique_canonical: true]}
      ]
  end

  @moduletag auth: Auth

  defp from(ip, browser \\ Browser.new(Auth)),
    do: %{browser | headers: [{"x-forwarded-for", ip}, {"user-agent", "Mozilla/5.0"}]}

  defp sign_up_from(ip, email) do
    {_browser, conn} =
      post(from(ip), "/sign-up/email", %{email: email, password: "correct horse", name: "Ada"})

    conn
  end

  defp sign_in_from(browser, ip, email, password \\ "correct horse") do
    post(from(ip, browser), "/sign-in/email", %{email: email, password: password})
  end

  test "an IP failing for many accounts is blocked, even with a right password" do
    assert sign_up_from("10.9.0.1", "ada@example.com").status == 200

    for email <- ["a@example.com", "b@example.com", "c@example.com"] do
      {_browser, conn} = sign_in_from(Browser.new(Auth), "10.9.9.9", email, "wrong")
      assert conn.status == 401
    end

    assert_received {:security, :credential_stuffing}
    {_browser, conn} = sign_in_from(Browser.new(Auth), "10.9.9.9", "ada@example.com")
    assert json(conn)["error"]["code"] == "too_many_attempts"

    # Elsewhere, fine.
    {_browser, conn} = sign_in_from(Browser.new(Auth), "10.9.9.8", "ada@example.com")
    assert conn.status == 200
  end

  test "sign-ups per IP, and emails that won't do" do
    assert sign_up_from("10.8.0.1", "one@example.com").status == 200
    assert sign_up_from("10.8.0.1", "two@example.com").status == 200

    assert json(sign_up_from("10.8.0.1", "three@example.com"))["error"]["code"] ==
             "too_many_sign_ups"

    assert_received {:security, :sign_up_limit}

    assert json(sign_up_from("10.8.0.2", "x@mailinator.com"))["error"]["code"] ==
             "disposable_email"

    assert json(sign_up_from("10.8.0.2", "x@sub.yopmail.com"))["error"]["code"] ==
             "disposable_email"

    assert json(sign_up_from("10.8.0.2", "x@no-mail.example"))["error"]["code"] ==
             "email_cannot_receive_mail"
  end

  test "bots, blocked IPs and regions get nowhere", %{browser: browser} do
    {_browser, conn} =
      post(%{browser | headers: [{"user-agent", "curl/8.4.0"}]}, "/sign-up/email", %{
        email: "a@example.com",
        password: "correct horse",
        name: "A"
      })

    assert json(conn)["error"]["code"] == "bot_blocked"

    {_browser, conn} = get(from("203.0.113.77"), "/ok")
    assert json(conn)["error"]["code"] == "ip_blocked"

    # The same client, as an IPv6 listener reports it.
    {_browser, conn} = get(from("::ffff:203.0.113.77"), "/ok")
    assert json(conn)["error"]["code"] == "ip_blocked"

    {_browser, conn} = get(from("10.0.0.3"), "/ok")
    assert json(conn)["error"]["code"] == "region_blocked"
    assert_received {:security, :region_blocked}
  end

  test "a sign-in from the other side of the world minutes later is blocked" do
    assert sign_up_from("10.0.0.1", "ada@example.com").status == 200

    {_browser, conn} = sign_in_from(Browser.new(Auth), "10.0.0.2", "ada@example.com")
    assert json(conn)["error"]["code"] == "sign_in_blocked"
    assert_received {:security, :impossible_travel}

    # From near the last place, fine.
    {_browser, conn} = sign_in_from(Browser.new(Auth), "10.0.0.1", "ada@example.com")
    assert conn.status == 200
  end

  test "velocity limits per user, and sign-ins dated for inactivity checks" do
    {browser, conn} =
      post(from("10.7.0.1"), "/sign-up/email", %{
        email: "ada@example.com",
        password: "correct horse",
        name: "Ada"
      })

    assert conn.status == 200

    {browser, _conn} = get(browser, "/list-sessions")
    {browser, _conn} = get(browser, "/list-sessions")
    {_browser, conn} = get(browser, "/list-sessions")
    assert json(conn)["error"]["code"] == "velocity_limited"

    assert Security.inactive_users(Auth, 30) == []

    Repo.update_all("users",
      set: [last_sign_in_at: DateTime.add(DateTime.utc_now(), -40 * 86_400)]
    )

    assert [%{email: "ada@example.com"}] = Security.inactive_users(Auth, 30)
  end

  @tag auth: PowAuth
  test "proof-of-work before sign-up, once per challenge", %{browser: browser} do
    {browser, conn} =
      post(browser, "/sign-up/email", %{
        email: "ada@example.com",
        password: "correct horse",
        name: "Ada"
      })

    assert json(conn)["error"]["code"] == "proof_of_work_required"

    {browser, conn} = get(browser, "/security/challenge")
    %{"challenge" => challenge, "difficulty" => 8} = json(conn)
    nonce = ProofOfWork.solve(challenge, 8)
    solved = %{browser | headers: [{"x-pow-challenge", challenge}, {"x-pow-nonce", nonce}]}

    {_browser, conn} =
      post(solved, "/sign-up/email", %{
        email: "a.da+news@gmail.com",
        password: "correct horse",
        name: "Ada"
      })

    assert conn.status == 200

    # Used up; and a solved one can't be forged.
    {_browser, conn} =
      post(solved, "/sign-up/email", %{
        email: "bob@example.com",
        password: "correct horse",
        name: "Bob"
      })

    assert json(conn)["error"]["code"] == "proof_of_work_required"

    # The same mailbox, spelled another way.
    {_browser, conn} = get(browser, "/security/challenge")
    challenge = json(conn)["challenge"]

    solved = %{
      browser
      | headers: [
          {"x-pow-challenge", challenge},
          {"x-pow-nonce", ProofOfWork.solve(challenge, 8)}
        ]
    }

    {_browser, conn} =
      post(solved, "/sign-up/email", %{
        email: "ada@googlemail.com",
        password: "correct horse",
        name: "Ada"
      })

    assert json(conn)["error"]["code"] == "email_already_used"
  end

  @tag auth: PowAuth
  test "a form sends the solved challenge as fields", %{browser: browser} do
    {browser, conn} = get(browser, "/security/challenge")
    challenge = json(conn)["challenge"]

    fields = %{
      "email" => "ada@example.com",
      "password" => "correct horse",
      "name" => "Ada",
      "pow_challenge" => challenge,
      "pow_nonce" => ProofOfWork.solve(challenge, 8),
      "authmk_redirect" => "/welcome"
    }

    {_browser, conn} = post_form(browser, "/sign-up/email", fields)
    assert conn.status == 303
    assert Plug.Conn.get_resp_header(conn, "location") == ["/welcome"]

    # Used up.
    {_browser, conn} =
      post_form(browser, "/sign-up/email", %{fields | "email" => "bob@example.com"})

    assert conn.status == 303
    assert [location] = Plug.Conn.get_resp_header(conn, "location")
    assert location =~ "error=proof_of_work_required"
  end
end

defmodule Authmk.SecuritySharedCountersTest do
  # With secondary storage, every node counts together; plus the blocked
  # addresses, and an on_event that fails.
  use Authmk.EmulationCase, async: true

  import ExUnit.CaptureLog

  alias Authmk.Test.Browser

  defmodule SharedStore do
    @moduledoc false
    # What Redis is to several nodes: one store, whoever asks.
    @behaviour Authmk.Storage

    alias Authmk.Storage.ETS

    @table [table: __MODULE__]

    def child_spec(_opts), do: ETS.child_spec(@table)
    def get(_opts, key), do: ETS.get(@table, key)
    def get_and_delete(_opts, key), do: ETS.get_and_delete(@table, key)
    def put(_opts, key, value, ttl), do: ETS.put(@table, key, value, ttl)
    def delete(_opts, key), do: ETS.delete(@table, key)
    def increment(_opts, key, ttl), do: ETS.increment(@table, key, ttl)
  end

  for name <- [Node1, Node2] do
    defmodule Module.concat(__MODULE__, name) do
      use Authmk,
        otp_app: :authmk,
        repo: Authmk.Test.Repo,
        base_url: "http://localhost:4000",
        background: :inline,
        rate_limit: [enabled: false],
        secondary_storage: Authmk.SecuritySharedCountersTest.SharedStore,
        advanced: [ip_address_headers: ["x-forwarded-for"]],
        plugins: [
          Authmk.Plugins.EmailPassword,
          {Authmk.Plugins.Security,
           credential_stuffing: [max_accounts: 2, max_failures: 10],
           geo_lookup: &Authmk.SecuritySharedCountersTest.geo/1,
           impossible_travel: [action: :block],
           blocked_ips: ["203.0.113.7", "2001:db8::/32", "not an address"],
           on_event: &Authmk.SecuritySharedCountersTest.event/2}
        ]
    end
  end

  alias __MODULE__.{Node1, Node2}

  def geo("198.51.100.1"), do: {:ok, %{country: "DE", latitude: 52.52, longitude: 13.40}}
  def geo("198.51.100.2"), do: {:ok, %{country: "US", latitude: 40.71, longitude: -74.0}}
  def geo(_ip), do: :error

  def event(%{type: type}, _ctx) do
    send(self(), {:security, type})
    raise "the app's alerting is down"
  end

  @moduletag auth: Node1

  setup do
    start_supervised!(SharedStore)
    start_supervised!(Node2)
    :ok
  end

  defp from(auth, ip),
    do: %{Browser.new(auth) | headers: [{"x-forwarded-for", ip}, {"user-agent", "Mozilla/5.0"}]}

  defp sign_in(auth, ip, email, password \\ "correct horse") do
    {_browser, conn} =
      post(from(auth, ip), "/sign-in/email", %{email: email, password: password})

    conn
  end

  test "failures on one node count on the other", %{browser: _browser} do
    {_browser, _user} = sign_up(from(Node1, "198.51.100.9"))

    capture_log(fn ->
      assert sign_in(Node1, "198.51.100.8", "a@example.com", "wrong").status == 401
      assert sign_in(Node2, "198.51.100.8", "b@example.com", "wrong").status == 401

      for auth <- [Node1, Node2] do
        conn = sign_in(auth, "198.51.100.8", "ada@example.com")
        assert json(conn)["error"]["code"] == "too_many_attempts"
      end
    end)

    assert sign_in(Node2, "198.51.100.9", "ada@example.com").status == 200
  end

  test "where a user last signed in is known to every node", %{browser: _browser} do
    {_browser, _user} = sign_up(from(Node1, "198.51.100.1"))

    # An on_event that raises is logged by its name, and the sign-in stays blocked.
    log =
      capture_log(fn ->
        refute sign_in(Node2, "198.51.100.2", "ada@example.com").status == 200
      end)

    assert_received {:security, :impossible_travel}
    assert log =~ "security on_event failed: RuntimeError"
    refute log =~ "alerting is down"
  end

  test "blocked addresses: one, and an IPv6 range", %{browser: _browser} do
    capture_log(fn ->
      for {ip, status} <- [
            {"203.0.113.7", 403},
            {"203.0.113.8", 200},
            {"2001:db8:1::1", 403},
            {"2001:db9::1", 200}
          ] do
        {_browser, conn} = get(from(Node1, ip), "/get-session")
        assert conn.status == status, ip
      end
    end)
  end
end

defmodule Authmk.SecurityMXTest do
  # The default check_mx, against a DNS server of the test's own. Not async:
  # the resolver's name servers are the whole VM's.
  use Authmk.EmulationCase, async: false

  defmodule Auth do
    use Authmk,
      otp_app: :authmk,
      repo: Authmk.Test.Repo,
      base_url: "http://localhost:4000",
      background: :inline,
      rate_limit: [enabled: false],
      plugins: [
        Authmk.Plugins.EmailPassword,
        {Authmk.Plugins.Security, email: [check_mx: true]}
      ]
  end

  @moduletag auth: Auth

  setup do
    {:ok, socket} = :gen_udp.open(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(socket)
    start_supervised!({Task, fn -> serve(socket) end})

    # Away from /etc/resolv.conf, which it otherwise reads again; and back.
    resolv_conf = :inet_db.res_option(:resolv_conf)
    on_exit(fn -> :ok = :inet_db.res_option(:resolv_conf, resolv_conf) end)
    :ok = :inet_db.res_option(:resolv_conf, ~c"")
    :ok = :inet_db.res_option(:nameservers, [{{127, 0, 0, 1}, port}])
  end

  defp serve(socket) do
    {:ok, {address, port, packet}} = :gen_udp.recv(socket, 0)
    {:ok, query} = :inet_dns.decode(packet)
    [question] = :inet_dns.msg(query, :qdlist)
    domain = :inet_dns.dns_query(question, :domain)
    type = :inet_dns.dns_query(question, :type)

    answers =
      for data <- records(to_string(domain), type),
          do: :inet_dns.make_rr(domain: domain, type: type, class: :in, ttl: 60, data: data)

    header =
      query |> :inet_dns.msg(:header) |> :inet_dns.make_header(qr: true, ra: true)

    reply =
      :inet_dns.make_msg(header: header, qdlist: [question], anlist: answers)

    :ok = :gen_udp.send(socket, address, port, :inet_dns.encode(reply))
    serve(socket)
  end

  defp records("mail.example", :mx), do: [{10, ~c"mx.mail.example"}]
  defp records("address-only.example", :a), do: [{192, 0, 2, 1}]
  defp records(_domain, _type), do: []

  test "domains with MX records or an address receive mail; others can't sign up", %{
    browser: browser
  } do
    for {domain, code} <- [
          {"mail.example", nil},
          {"address-only.example", nil},
          {"no-mail.example", "email_cannot_receive_mail"}
        ] do
      {_browser, conn} =
        post(browser, "/sign-up/email", %{
          email: "ada@" <> domain,
          password: "correct horse",
          name: "Ada"
        })

      assert json(conn)["error"]["code"] == code, domain
    end
  end
end
