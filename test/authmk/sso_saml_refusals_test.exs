defmodule Authmk.SSOSAMLRefusalsTest do
  # Messages from the identity provider that are signed right but aren't
  # right, encrypted in ways providers do, or posted single logout. The flow
  # itself is in sso_saml_test.
  use Authmk.EmulationCase, async: true

  import ExUnit.CaptureLog

  alias Authmk.Plugins.SSO
  alias Authmk.Plugins.SSO.SAML.{Certificates, Logout, RedirectBinding}
  alias Authmk.Test.{Browser, SAMLIdP}

  @base "http://localhost:4000/auth"
  @slo @base <> "/sso/saml2/slo/okta"

  # What an app's own plugin may answer to a sign-in.
  defmodule Gatekeeper do
    use Authmk.Plugin

    @impl true
    def sign_in_challenge(%{email: "step@acme.example"}, _remember_me, ctx),
      do: {:challenge, %{redirect_url: "/second-step"}, ctx}

    def sign_in_challenge(%{email: "code@acme.example"}, _remember_me, ctx),
      do: {:challenge, %{code: true}, ctx}

    def sign_in_challenge(%{email: "blocked@acme.example"}, _remember_me, _ctx),
      do: {:error, Authmk.Error.new(:forbidden)}

    def sign_in_challenge(_user, _remember_me, ctx), do: {:cont, ctx}
  end

  defmodule Auth do
    use Authmk,
      otp_app: :authmk,
      repo: Authmk.Test.Repo,
      base_url: "http://localhost:4000",
      background: :inline,
      rate_limit: [enabled: false],
      plugins: [
        Authmk.Plugins.EmailPassword,
        Authmk.SSOSAMLRefusalsTest.Gatekeeper,
        {Authmk.Plugins.SSO,
         saml: [signing_keys: &__MODULE__.signing_keys/0],
         default_providers: [
           [
             provider_id: "okta",
             domain: "acme.example",
             saml: [
               entity_id: "https://idp.acme.example/saml",
               sso_url: "https://idp.acme.example/sso",
               slo_url: "https://idp.acme.example/slo",
               certificates: [File.read!("test/fixtures/saml/idp-rsa.crt")]
             ]
           ],
           [
             provider_id: "portal",
             saml: [
               entity_id: "https://idp.acme.example/saml",
               sso_url: "https://idp.acme.example/sso",
               certificates: [File.read!("test/fixtures/saml/idp-rsa.crt")],
               allow_idp_initiated: true
             ]
           ]
         ]}
      ]

    # Read when the auth module starts, as from runtime config.
    def signing_keys do
      [
        [
          private_key: File.read!("test/fixtures/saml/sp-rsa.key"),
          certificate: File.read!("test/fixtures/saml/sp-rsa.crt")
        ]
      ]
    end
  end

  # No keys of its own: requests and answers go unsigned.
  defmodule KeylessAuth do
    use Authmk,
      otp_app: :authmk,
      repo: Authmk.Test.Repo,
      base_url: "http://localhost:4000",
      background: :inline,
      rate_limit: [enabled: false],
      plugins: [
        {Authmk.Plugins.SSO,
         default_providers: [
           [
             provider_id: "okta",
             saml: [
               entity_id: "https://idp.acme.example/saml",
               sso_url: "https://idp.acme.example/sso",
               slo_url: "https://idp.acme.example/slo",
               certificates: [File.read!("test/fixtures/saml/idp-rsa.crt")],
               allow_idp_initiated: true
             ]
           ]
         ]}
      ]
  end

  @moduletag auth: Auth

  defp to(provider_id),
    do: [
      acs_url: @base <> "/sso/saml2/acs/" <> provider_id,
      audience: @base <> "/sso/saml2/metadata/" <> provider_id
    ]

  # The identity provider's page posts a form, without our cookies.
  defp idp_posts(path, params, auth \\ Auth) do
    {_idp_page, conn} =
      Browser.post_form(Browser.new(auth, origin: "https://idp.acme.example"), path, params)

    redirected_to(conn)
  end

  defp post_to_acs(response, provider_id \\ "portal", auth \\ Auth),
    do: idp_posts("/sso/saml2/acs/" <> provider_id, %{SAMLResponse: response}, auth)

  defp follow(browser, location) do
    uri = URI.parse(location)
    path = String.replace_prefix(uri.path, "/auth", "")
    {browser, conn} = get(browser, path, URI.decode_query(uri.query))
    {browser, redirected_to(conn)}
  end

  defp signed_in_email(browser) do
    {_browser, conn} = get(browser, "/get-session")
    (json(conn) || %{})["user"]["email"]
  end

  defp refused(response, reason) do
    log =
      capture_log(fn ->
        assert post_to_acs(response) =~ "/auth/error?error=invalid_saml_response"
      end)

    assert log =~ "(#{reason})", "expected #{reason}, got: #{log}"
  end

  defp accepted(response) do
    {browser, destination} = follow(Browser.new(Auth), post_to_acs(response))
    assert destination == "/"
    signed_in_email(browser)
  end

  describe "responses signed by the provider" do
    test "still need every part of an assertion for us, now" do
      edit = &SAMLIdP.edited_response(to("portal"), &1)
      drop = fn regex -> &Regex.replace(regex, &1, "") end

      for {response, reason} <- [
            {edit.(drop.(~r{<saml:Conditions.*</saml:Conditions>})), :invalid_conditions},
            {edit.(drop.(~r{<saml:AudienceRestriction>.*</saml:AudienceRestriction>})),
             :invalid_audience},
            {edit.(drop.(~r{<saml:AuthnStatement [^>]*>})), :no_authn_statement},
            {edit.(drop.(~r{(?<=<saml:Conditions )NotBefore="[^"]*" NotOnOrAfter="[^"]*"})),
             :invalid_time},
            {edit.(&Regex.replace(~r{NotBefore="[^"]*"}, &1, ~s(NotBefore="soon"))),
             :invalid_time},
            {edit.(&Regex.replace(~r{NotOnOrAfter="[^"]*"}, &1, ~s(NotOnOrAfter="never"))),
             :invalid_time},
            {edit.(
               &Regex.replace(~r{Recipient="[^"]*"}, &1, ~s(Recipient="https://evil.example"))
             ), :invalid_subject_confirmation},
            {edit.(&String.replace(&1, "cm:bearer", "cm:sender-vouches")),
             :invalid_subject_confirmation},
            {edit.(&String.replace(&1, "ada@acme.example</saml:NameID>", "</saml:NameID>")),
             :invalid_subject},
            {edit.(
               &Regex.replace(
                 ~r{(<saml:Assertion [^>]*>)<saml:Issuer>[^<]*</saml:Issuer>},
                 &1,
                 "\\1"
               )
             ), :invalid_issuer},
            {edit.(
               &Regex.replace(~r{<saml:Issuer>[^<]*</saml:Issuer>}, &1, "\\0\\0", global: false)
             ), :invalid_issuer}
          ] do
        refused(response, reason)
      end

      no_assertion =
        SAMLIdP.edited_response(
          [sign: :none] ++ to("portal"),
          drop.(~r{<saml:Assertion.*</saml:Assertion>})
        )

      refused(no_assertion, :no_assertion)
      refused(Base.encode64(logout_request("ada@acme.example")), :not_a_response)
    end

    test "may leave out what's optional: the Response's Issuer and Destination" do
      response =
        SAMLIdP.edited_response(to("portal"), fn xml ->
          xml
          |> String.replace(~r{ Destination="[^"]*"}, "", global: false)
          |> String.replace(~r{<saml:Issuer>[^<]*</saml:Issuer>}, "", global: false)
        end)

      assert accepted(response) == "ada@acme.example"

      # Signed as a whole, it must say where it was sent.
      whole =
        ([sign: :none] ++ to("portal"))
        |> SAMLIdP.response()
        |> Base.decode64!()
        |> String.replace(~r{ Destination="[^"]*"}, "", global: false)
        |> SAMLIdP.sign("Response")

      refused(Base.encode64(whole), :invalid_destination)
    end

    test "name the user by an email NameID, without an email attribute" do
      opts = [name_id: "grace@acme.example", attributes: %{}] ++ to("portal")
      email = "urn:oasis:names:tc:SAML:1.1:nameid-format:emailAddress"
      persistent = "urn:oasis:names:tc:SAML:2.0:nameid-format:persistent"

      assert opts |> SAMLIdP.edited_response(&String.replace(&1, persistent, email)) |> accepted() ==
               "grace@acme.example"

      # Any other NameID is no email address.
      {browser, location} =
        follow(Browser.new(Auth), post_to_acs(SAMLIdP.response([name_id: "x@y.example"] ++ opts)))

      assert location =~ "/auth/error?error="
      assert signed_in_email(browser) == nil
    end
  end

  describe "encrypted assertions" do
    @oaep_mgf1p "http://www.w3.org/2001/04/xmlenc#rsa-oaep-mgf1p"
    @oaep "http://www.w3.org/2009/xmlenc11#rsa-oaep"

    defp encrypted(edit) do
      ([encrypt_for: SAMLIdP.fixture("sp-rsa.crt")] ++ to("portal"))
      |> SAMLIdP.response()
      |> Base.decode64!()
      |> edit.()
      |> Base.encode64()
    end

    defp oaep_method(xml, inner) do
      String.replace(
        xml,
        ~s(<xenc:EncryptionMethod Algorithm="#{@oaep_mgf1p}"/>),
        ~s(<xenc:EncryptionMethod Algorithm="#{@oaep}">#{inner}</xenc:EncryptionMethod>)
      )
    end

    defp mgf(name),
      do:
        ~s(<e:MGF xmlns:e="http://www.w3.org/2009/xmlenc11#" Algorithm="http://www.w3.org/2009/xmlenc11##{name}"/>)

    # The content key wrapped again, with SHA-256 for the digest and the mask.
    defp rewrap_sha256(xml) do
      {:ok, key} = Certificates.private_key(SAMLIdP.fixture("sp-rsa.key"))
      {:ok, %{key: {:rsa, public}}} = Certificates.parse(SAMLIdP.fixture("sp-rsa.crt"))
      [_, wrapped] = Regex.run(~r{<xenc:CipherValue>([^<]+)}, xml)
      oaep = &[rsa_padding: :rsa_pkcs1_oaep_padding, rsa_oaep_md: &1, rsa_mgf1_md: &1]
      content_key = :public_key.decrypt_private(Base.decode64!(wrapped), key, oaep.(:sha))
      again = :public_key.encrypt_public(content_key, public, oaep.(:sha256))
      String.replace(xml, wrapped, Base.encode64(again))
    end

    @sha256 ~s(<ds:DigestMethod Algorithm="http://www.w3.org/2001/04/xmlenc#sha256"/>)

    test "with the key next to the data, or RSA-OAEP's newer form, are read" do
      beside =
        encrypted(fn xml ->
          [key_info, key] =
            Regex.run(
              ~r{<ds:KeyInfo [^>]*>(<xenc:EncryptedKey>.*</xenc:EncryptedKey>)</ds:KeyInfo>},
              xml
            )

          key =
            String.replace(
              key,
              "<xenc:EncryptedKey>",
              ~s(<xenc:EncryptedKey xmlns:xenc="http://www.w3.org/2001/04/xmlenc#">)
            )

          xml
          |> String.replace(key_info, "")
          |> String.replace("</xenc:EncryptedData>", "</xenc:EncryptedData>" <> key)
        end)

      assert accepted(beside) == "ada@acme.example"
      assert accepted(encrypted(&oaep_method(&1, ""))) == "ada@acme.example"
      assert accepted(encrypted(&oaep_method(&1, mgf("mgf1sha1")))) == "ada@acme.example"

      sha256 = &(&1 |> rewrap_sha256() |> oaep_method(@sha256 <> mgf("mgf1sha256")))
      assert accepted(encrypted(sha256)) == "ada@acme.example"
    end

    test "with unknown algorithms, missing parts or broken data are refused" do
      method = ~s(<xenc:EncryptionMethod Algorithm="#{@oaep_mgf1p}"/>)
      pkcs1 = "http://www.w3.org/2001/04/xmlenc#rsa-1_5"

      last_value =
        ~r{<xenc:CipherValue>[^<]*(?=</xenc:CipherValue></xenc:CipherData></xenc:EncryptedData>)}

      for edit <- [
            &oaep_method(&1, mgf("mgf1sha512")),
            &oaep_method(&1, mgf("mgf1sha256")),
            &String.replace(&1, @oaep_mgf1p, pkcs1),
            &String.replace(&1, method, ""),
            # Too short to hold an IV and a tag.
            &Regex.replace(last_value, &1, "<xenc:CipherValue>AAAA"),
            # Not a wrapped key.
            &Regex.replace(~r{<xenc:CipherValue>[^<]+}, &1, "<xenc:CipherValue>AAAA",
              global: false
            )
          ] do
        refused(encrypted(edit), :undecryptable)
      end
    end
  end

  describe "finishing a sign-in" do
    test "unknown providers and used or made-up codes" do
      response = SAMLIdP.response(to("portal"))
      assert post_to_acs(response, "nobody") =~ "error=sso_provider_not_found"

      {browser, location} =
        follow(Browser.new(Auth), @base <> "/sso/saml2/finish?code=made-up")

      assert location =~ "error=invalid_saml_response"
      assert signed_in_email(browser) == nil

      # A code works once.
      finish = post_to_acs(response)
      assert {_browser, "/"} = follow(Browser.new(Auth), finish)
      {again, location} = follow(Browser.new(Auth), finish)
      assert location =~ "error=invalid_saml_response"
      assert signed_in_email(again) == nil
    end

    test "an answer to another request than this browser's is refused", %{browser: browser} do
      {browser, conn} = post(browser, "/sign-in/sso", %{provider_id: "okta"})
      state = URI.decode_query(URI.parse(json(conn)["url"]).query)["RelayState"]
      response = SAMLIdP.response([in_response_to: "_someone-elses"] ++ to("okta"))

      finish = idp_posts("/sso/saml2/acs/okta", %{SAMLResponse: response, RelayState: state})
      {browser, location} = follow(browser, finish)
      assert location =~ "error=state_mismatch"
      assert signed_in_email(browser) == nil
    end

    test "a provider without a domain can't take over an account" do
      {_eve, _user} = sign_up(Browser.new(Auth), %{email: "eve@acme.example"})
      opts = [name_id: "e-1", attributes: %{"email" => ["eve@acme.example"]}] ++ to("portal")

      {browser, location} = follow(Browser.new(Auth), post_to_acs(SAMLIdP.response(opts)))
      assert location =~ "error=account_not_linked"
      assert signed_in_email(browser) == nil
    end

    test "plugins may ask for another step, or refuse" do
      for {email, expected} <- [
            {"step@acme.example", "/second-step"},
            {"code@acme.example", "error=additional_verification_required"},
            {"blocked@acme.example", "error=forbidden"}
          ] do
        opts = [name_id: email, attributes: %{"email" => [email]}] ++ to("portal")
        {browser, location} = follow(Browser.new(Auth), post_to_acs(SAMLIdP.response(opts)))
        assert location =~ expected
        assert signed_in_email(browser) == nil
      end
    end
  end

  defp logout_request(name_id, session_index \\ nil, provider_id \\ "okta") do
    Logout.request_xml(%{
      id: "_idp" <> Integer.to_string(System.unique_integer([:positive])),
      issuer: SAMLIdP.entity_id(),
      destination: @base <> "/sso/saml2/slo/" <> provider_id,
      name_id: name_id,
      name_id_format: "urn:oasis:names:tc:SAML:2.0:nameid-format:persistent",
      session_index: session_index
    })
  end

  describe "single logout, posted" do
    # Signed in with the identity provider's session "_s1".
    defp signed_in(provider_id, auth \\ Auth) do
      if provider_id == "okta" and auth == Auth do
        {browser, conn} = post(Browser.new(Auth), "/sign-in/sso", %{provider_id: "okta"})
        %{"url" => url} = json(conn)

        %{params: params} =
          Authmk.Testing.SAMLIdP.response(url,
            issuer: SAMLIdP.entity_id(),
            private_key: SAMLIdP.fixture("idp-rsa.key"),
            name_id: "ada@acme.example",
            attributes: %{"email" => ["ada@acme.example"]}
          )

        {browser, "/"} = follow(browser, idp_posts("/sso/saml2/acs/okta", params))
        browser
      else
        finish = post_to_acs(SAMLIdP.response(to(provider_id)), provider_id, auth)
        {browser, "/"} = follow(Browser.new(auth), finish)
        browser
      end
    end

    defp slo(xml, param \\ :SAMLRequest, provider_id \\ "okta", auth \\ Auth),
      do: idp_posts("/sso/saml2/slo/" <> provider_id, %{param => Base.encode64(xml)}, auth)

    defp signed(xml, key \\ "idp-rsa.key"), do: SAMLIdP.sign(xml, "LogoutRequest", key)

    test "a signed request ends the named session, and only that one" do
      ada = signed_in("okta")

      # Another of the provider's sessions.
      assert slo(signed(logout_request("ada@acme.example", "_s2"))) =~
               "https://idp.acme.example/slo?SAMLResponse="

      assert signed_in_email(ada) == "ada@acme.example"

      assert "https://idp.acme.example/slo?" <> answer =
               slo(signed(logout_request("ada@acme.example", "_s1")))

      {:ok, sp_certificate} = Certificates.parse(SAMLIdP.fixture("sp-rsa.crt"))
      assert {:ok, xml, _state} = RedirectBinding.verify(answer, "SAMLResponse", [sp_certificate])
      assert xml =~ "status:Success"
      assert signed_in_email(ada) == nil
    end

    test "requests that aren't right sign nobody out" do
      ada = signed_in("okta")
      good = logout_request("ada@acme.example")
      past = DateTime.utc_now() |> DateTime.add(-3600) |> DateTime.to_iso8601()
      issued = &String.replace(good, ~r{IssueInstant="[^"]*"}, &1)
      until = &String.replace(good, ~r{IssueInstant=}, ~s(NotOnOrAfter="#{&1}" IssueInstant=))

      for {xml, reason} <- [
            {good, :unsigned},
            {signed(good, "sp-rsa.key"), :invalid_signature},
            {String.replace(signed(good), "ada@", "bob@"), :invalid_digest},
            {signed(String.replace(good, "idp.acme.example/saml", "evil.example")),
             :invalid_issuer},
            {signed(String.replace(good, ~r{<saml:Issuer>.*</saml:Issuer>}, "")),
             :invalid_issuer},
            {signed(String.replace(good, "slo/okta", "slo/portal")), :invalid_destination},
            {signed(issued.(~s(IssueInstant="#{past}"))), :expired},
            {signed(issued.("")), :invalid_time},
            {signed(issued.(~s(IssueInstant="today"))), :invalid_time},
            {signed(until.(past)), :expired},
            {signed(String.replace(good, ~r{<saml:NameID.*</saml:NameID>}, "")),
             :invalid_subject},
            {signed(String.replace(good, ~s(Version="2.0"), ~s(Version="1.1"))),
             :unsupported_version},
            {"<x/>", :not_a_logout_message}
          ] do
        log = capture_log(fn -> assert slo(xml) =~ "error=invalid_saml_logout" end)
        assert log =~ "(#{reason})", "expected #{reason}, got: #{log}"
      end

      for params <- [%{SAMLRequest: "not base64!"}, %{}] do
        log =
          capture_log(fn ->
            assert idp_posts("/sso/saml2/slo/okta", params) =~ "error=invalid_saml_logout"
          end)

        assert log =~ "(invalid_encoding)"
      end

      assert slo(signed(good), :SAMLRequest, "nobody") =~ "error=sso_provider_not_found"
      assert signed_in_email(ada) == "ada@acme.example"

      # Destination may be left out, and a time limit still to come is fine.
      soon = DateTime.utc_now() |> DateTime.add(60) |> DateTime.to_iso8601()
      xml = String.replace(until.(soon), ~r{ Destination="[^"]*"}, "")
      assert slo(signed(xml)) =~ "SAMLResponse="
      assert signed_in_email(ada) == nil
    end

    test "a provider without a logout URL gets no answer, and none is asked" do
      ada = signed_in("portal")
      xml = signed(logout_request("ada@acme.example", nil, "portal"))
      assert slo(xml, :SAMLRequest, "portal") == "/"
      assert signed_in_email(ada) == nil

      ada = signed_in("portal")
      {ada, conn} = post(ada, "/sso/saml2/logout")
      assert json(conn) == %{"redirect" => false}
      assert signed_in_email(ada) == nil

      # Nor for sessions that didn't come from a provider.
      {bob, _user} = sign_up(Browser.new(Auth), %{email: "bob@acme.example"})
      {bob, conn} = post(bob, "/sso/saml2/logout")
      assert json(conn) == %{"redirect" => false}
      assert signed_in_email(bob) == nil
    end

    test "the provider's failure is told, and an answer to nothing refused" do
      for {edit, expected} <- [
            {&String.replace(&1, "status:Success", "status:Responder"),
             ~r{\A/bye\?error=saml_logout_failed}},
            {&String.replace(&1, ~r{<samlp:Status>.*</samlp:Status>}, ""),
             ~r{\A/bye\?error=saml_logout_failed}},
            {&String.replace(&1, ~r{InResponseTo="[^"]*"}, ~s(InResponseTo="_other")),
             ~r{error=invalid_saml_logout}}
          ] do
        {_ada, conn} = post(signed_in("okta"), "/sso/saml2/logout", %{callback_url: "/bye"})
        sent = URI.decode_query(URI.parse(json(conn)["url"]).query)
        request = sent["SAMLRequest"] |> Base.decode64!() |> :zlib.unzip()
        [_, request_id] = Regex.run(~r/ ID="([^"]+)"/, request)

        answer =
          %{
            id: "_answer",
            issuer: SAMLIdP.entity_id(),
            destination: @slo,
            in_response_to: request_id
          }
          |> Logout.response_xml()
          |> edit.()
          |> SAMLIdP.sign("LogoutResponse")

        params = %{SAMLResponse: Base.encode64(answer), RelayState: sent["RelayState"]}
        assert idp_posts("/sso/saml2/slo/okta", params) =~ expected
      end
    end

    @tag auth: KeylessAuth
    test "without keys of its own, the app's messages go unsigned" do
      ada = signed_in("okta", KeylessAuth)
      {_ada, conn} = post(ada, "/sso/saml2/logout")
      sent = URI.decode_query(URI.parse(json(conn)["url"]).query)
      assert sent["SAMLRequest"]
      refute Map.has_key?(sent, "Signature")

      # The provider's still have to be signed.
      ada = signed_in("okta", KeylessAuth)
      request = logout_request("ada@acme.example")

      capture_log(fn ->
        assert slo(request, :SAMLRequest, "okta", KeylessAuth) =~ "error=invalid_saml_logout"
      end)

      assert signed_in_email(ada) == "ada@acme.example"
      refute slo(signed(request), :SAMLRequest, "okta", KeylessAuth) =~ "Signature="
      assert signed_in_email(ada) == nil
    end
  end

  describe "settings are checked" do
    test "when registering a provider", %{browser: browser} do
      {owner, _user} = sign_up(browser)
      certificate = SAMLIdP.certificate()
      ed25519 = :public_key.pkix_test_root_cert(~c"ed", key: {:namedCurve, :ed25519}).cert

      good = %{
        entity_id: "https://idp.globex.example",
        sso_url: "https://idp.globex.example/sso",
        certificates: [certificate]
      }

      for {bad, message} <- [
            {%{certificates: []}, "Give 1 to 10"},
            {%{certificates: List.duplicate(certificate, 11)}, "Give 1 to 10"},
            {%{certificates: nil}, "Give 1 to 10"},
            {%{certificates: [1]}, "X.509"},
            {%{certificates: [SAMLIdP.fixture("idp-rsa.key")]}, "X.509"},
            {%{certificates: [certificate <> certificate]}, "X.509"},
            {%{certificates: [Base.encode64(ed25519)]}, "RSA or EC"},
            {%{sso_url: nil}, "sso_url must be an HTTPS URL"},
            {%{slo_url: "http://idp.globex.example/slo"}, "slo_url must be an HTTPS URL"},
            {%{entity_id: ""}, "entity_id"},
            {%{mapping: %{role: "groups"}}, "mapping keys are"},
            {%{mapping: %{email: 1}}, "mapping keys are"},
            {%{mapping: "email"}, "mapping must be an object"},
            {%{allow_idp_initiated: "yes"}, "allow_idp_initiated"}
          ] do
        params = %{provider_id: "globex", saml_config: Map.merge(good, bad)}
        {_owner, conn} = post(owner, "/sso/register", params)
        assert conn.status == 400
        assert json(conn)["error"]["message"] =~ message
      end

      {_owner, conn} = post(owner, "/sso/register", %{provider_id: "globex", saml_config: good})
      assert %{"provider_id" => "globex", "type" => "saml"} = json(conn)
    end

    test "when the app starts" do
      key = SAMLIdP.fixture("sp-rsa.key")
      certificate = SAMLIdP.fixture("sp-rsa.crt")
      init = fn opts -> fn -> SSO.init(opts) end end

      for pair <- [
            [private_key: SAMLIdP.fixture("idp-ec.key"), certificate: certificate],
            [private_key: certificate, certificate: certificate],
            [private_key: nil, certificate: certificate],
            [private_key: key, certificate: "nope"]
          ] do
        assert_raise ArgumentError,
                     ~r/signing_keys need an RSA/,
                     init.(saml: [signing_keys: [pair]])
      end

      provider = &[default_providers: [[provider_id: "okta", saml: &1]]]
      urls = [entity_id: "https://idp.example", sso_url: "https://idp.example/sso"]

      assert_raise ArgumentError, ~r/okta: saml needs entity_id/, init.(provider.(urls))

      assert_raise ArgumentError,
                   ~r/okta: invalid certificate/,
                   init.(provider.([certificates: ["nope"]] ++ urls))
    end
  end
end
