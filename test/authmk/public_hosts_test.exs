defmodule Authmk.PublicHostsTest do
  # URLs someone else chose are only fetched from public addresses. With the
  # app's own DNS check left out: hosts resolve as they do in production.
  # Hosts here are IP literals or localhost, so nothing asks a DNS server.
  use Authmk.EmulationCase, async: true

  alias Authmk.Context
  alias Authmk.OAuth.HTTP

  defmodule Auth do
    use Authmk,
      otp_app: :authmk,
      repo: Authmk.Test.Repo,
      base_url: "http://localhost:4000",
      background: :inline,
      rate_limit: [enabled: false],
      plugins: [Authmk.Plugins.EmailPassword, Authmk.Plugins.SSO],
      advanced: [http_options: [plug: {Req.Test, __MODULE__}]]
  end

  # Real sockets, bound to loopback: they can only reach loopback, so no
  # packet to a public address leaves the machine.
  defmodule SocketAuth do
    use Authmk,
      otp_app: :authmk,
      repo: Authmk.Test.Repo,
      base_url: "http://localhost:4000",
      advanced: [
        http_options: [connect_options: [timeout: 500, transport_opts: [ip: {127, 0, 0, 1}]]]
      ]
  end

  # Longer than any DNS name: refused by the resolver itself.
  @unresolvable String.duplicate("a", 300)

  describe "registering an SSO issuer" do
    @describetag auth: Auth

    defp register(browser, issuer) do
      {_browser, conn} =
        post(browser, "/sso/register", %{
          provider_id: "acme",
          issuer: issuer,
          domain: "acme.example",
          oidc_config: %{client_id: "acme-id", client_secret: "client-secret"}
        })

      json(conn)
    end

    test "refuses private, local, multicast and unresolvable hosts", %{browser: browser} do
      test = self()

      Req.Test.stub(Auth, fn conn ->
        send(test, :fetched)
        Req.Test.json(conn, %{})
      end)

      {browser, _user} = sign_up(browser)

      for host <- [
            "localhost",
            "127.0.0.1",
            "10.1.2.3",
            "172.16.0.1",
            "192.168.1.1",
            "169.254.169.254",
            "100.64.0.1",
            "0.0.0.0",
            "224.0.0.1",
            "255.255.255.255",
            "[::1]",
            "[::]",
            "[::ffff:10.0.0.1]",
            # IPv4 addresses inside IPv6 ones: NAT64, 6to4, IPv4-compatible.
            "[64:ff9b::10.0.0.1]",
            "[64:ff9b::a9fe:a9fe]",
            "[64:ff9b:1::808:808]",
            "[2002:7f00:1::1]",
            "[2002:c0a8:101::1]",
            "[::127.0.0.1]",
            "[2001:0:4136:e378:8000:63bf:3fff:fdd2]",
            "[fd00::1]",
            "[fe80::1]",
            "[ff02::1]",
            @unresolvable
          ] do
        message = register(browser, "https://#{host}")["error"]["message"]
        assert message =~ "isn't public", "#{host}: #{message}"
      end

      refute_received :fetched
    end

    test "reads the document of a public address", %{browser: browser} do
      {browser, _user} = sign_up(browser)

      for issuer <- [
            "https://192.0.2.1",
            "https://[2001:db8::1]",
            # What an IPv6-only network resolves a public IPv4 host to.
            "https://[64:ff9b::c000:201]",
            "https://[2002:c000:201::1]"
          ] do
        Req.Test.stub(Auth, fn conn ->
          Req.Test.json(conn, %{
            "issuer" => issuer,
            "authorization_endpoint" => issuer <> "/authorize",
            "token_endpoint" => issuer <> "/token",
            "jwks_uri" => issuer <> "/jwks"
          })
        end)

        body = register(browser, issuer)
        assert body["issuer"] == issuer, inspect(body)

        {_browser, _conn} = post(browser, "/sso/delete-provider", %{provider_id: "acme"})
      end
    end
  end

  # The address is checked again where the socket connects.
  describe "connections" do
    @describetag auth: SocketAuth

    defp fetch(auth, url) do
      ctx = HTTP.public_hosts_only(Context.new(auth.config()))
      {:error, %{reason: reason}} = HTTP.get(ctx, url)
      reason
    end

    test "to a private address are refused before a socket opens" do
      {:ok, listener} = :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}, active: false])
      on_exit(fn -> :gen_tcp.close(listener) end)
      {:ok, port} = :inet.port(listener)

      for host <- ["127.0.0.1", "localhost", "[::1]"] do
        assert fetch(SocketAuth, "https://#{host}:#{port}/") == :eaddrnotavail, host
      end

      assert :gen_tcp.accept(listener, 0) == {:error, :timeout}
    end

    test "to a host that doesn't resolve fail" do
      assert fetch(SocketAuth, "https://#{@unresolvable}/") == :nxdomain
    end

    # Bound to loopback, the system refuses it. authmk doesn't.
    test "to a public address are let through" do
      refute fetch(SocketAuth, "https://192.0.2.1/") in [:eaddrnotavail, :timeout]
    end
  end
end
