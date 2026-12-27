defmodule Authmk.SSODomainDNSTest do
  # Domain verification with real DNS lookups, against a name server started
  # here. Not async: the name server is set for the whole VM.
  use Authmk.EmulationCase, async: false

  alias Authmk.Test.SAMLIdP

  defmodule Auth do
    use Authmk,
      otp_app: :authmk,
      repo: Authmk.Test.Repo,
      base_url: "http://localhost:4000",
      background: :inline,
      rate_limit: [enabled: false],
      plugins: [Authmk.Plugins.EmailPassword, Authmk.Plugins.SSO]
  end

  @moduletag auth: Auth

  setup do
    records = start_supervised!({Agent, fn -> %{} end})
    {:ok, socket} = :gen_udp.open(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(socket)
    server = start_supervised!({Task, fn -> serve(socket, records) end})
    :ok = :gen_udp.controlling_process(socket, server)

    # Without a resolv.conf to watch, which would bring the system's back.
    before = for key <- [:resolv_conf, :nameservers], do: {key, :inet_db.res_option(key)}
    :ok = :inet_db.res_option(:resolv_conf, ~c"")
    :ok = :inet_db.res_option(:nameservers, [{{127, 0, 0, 1}, port}])
    on_exit(fn -> for {key, value} <- before, do: :inet_db.res_option(key, value) end)

    %{publish: fn name, values -> Agent.update(records, &Map.put(&1, name, values)) end}
  end

  # Answers TXT queries from `records`: `%{name => [strings of a record]}`.
  defp serve(socket, records) do
    case :gen_udp.recv(socket, 0) do
      {:ok, {address, port, packet}} ->
        :ok = :gen_udp.send(socket, address, port, answer(packet, Agent.get(records, & &1)))
        serve(socket, records)

      {:error, :closed} ->
        :ok
    end
  end

  # RFC 1035: the header, the question as asked, then the answers, each
  # naming the question (a pointer to offset 12).
  defp answer(<<id::binary-2, _flags::16, 1::16, _counts::48, rest::binary>>, records) do
    {name, question_size} = name(rest, [], 0)
    question = binary_part(rest, 0, question_size + 4)
    answers = Map.get(records, name, [])

    body =
      for strings <- answers, into: "" do
        data = for string <- strings, into: "", do: <<byte_size(string), string::binary>>
        <<0xC00C::16, 16::16, 1::16, 0::32, byte_size(data)::16, data::binary>>
      end

    <<id::binary, 0x8180::16, 1::16, length(answers)::16, 0::32, question::binary, body::binary>>
  end

  defp name(<<0, _rest::binary>>, labels, size),
    do: {labels |> Enum.reverse() |> Enum.join("."), size + 1}

  defp name(<<length, label::binary-size(length), rest::binary>>, labels, size),
    do: name(rest, [label | labels], size + 1 + length)

  test "the TXT record proves the domain", %{browser: browser, publish: publish} do
    {owner, _user} = sign_up(browser)

    {owner, conn} =
      post(owner, "/sso/register", %{
        provider_id: "acme",
        domain: "acme.example",
        saml_config: %{
          entity_id: "https://idp.acme.example",
          sso_url: "https://idp.acme.example/sso",
          certificate: SAMLIdP.certificate()
        }
      })

    assert json(conn)["domain_verified"] == false

    {owner, conn} = post(owner, "/sso/request-domain-verification", %{provider_id: "acme"})
    %{"record" => record, "value" => value} = json(conn)
    verify = fn -> owner |> post("/sso/verify-domain", %{provider_id: "acme"}) |> elem(1) end

    # Not there yet, or with other values.
    assert json(verify.())["error"]["code"] == "domain_not_verified"
    publish.(record, [["v=spf1 -all"], [value <> "x"]])
    assert json(verify.())["error"]["code"] == "domain_not_verified"

    # DNS may split a long value into strings.
    {first, second} = String.split_at(value, 20)
    publish.(record, [["v=spf1 -all"], [first, second]])
    assert json(verify.()) == %{"domain_verified" => true}
  end
end
