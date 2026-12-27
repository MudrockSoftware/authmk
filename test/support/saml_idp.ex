defmodule Authmk.Test.SAMLIdP do
  @moduledoc false
  # The test identity provider: Authmk.Testing.SAMLIdP with this suite's key
  # pair. The fixtures in test/fixtures/saml, signed by xmlsec1, check the
  # verifier independently of it.

  alias Authmk.Plugins.SSO.SAML.{C14N, Certificates, XML}
  alias Authmk.Testing.SAMLIdP

  @fixtures "test/fixtures/saml/"
  @assertion "urn:oasis:names:tc:SAML:2.0:assertion"
  @ds "http://www.w3.org/2000/09/xmldsig#"

  def entity_id, do: "https://idp.acme.example/saml"
  def certificate, do: fixture("idp-rsa.crt")
  def other_certificate, do: fixture("idp-ec.crt")
  def fixture(name), do: File.read!(@fixtures <> name)

  @doc "A base64 Response; options as Authmk.Testing.SAMLIdP.build/1."
  def response(opts) do
    defaults = [
      issuer: entity_id(),
      private_key: fixture("idp-rsa.key"),
      name_id: "ada@acme.example",
      attributes: %{
        "email" => ["ada@acme.example"],
        "firstName" => ["Ada"],
        "lastName" => ["Lovelace"]
      }
    ]

    SAMLIdP.build(Keyword.merge(defaults, opts))
  end

  @doc """
  A base64 Response with `edit` applied to its XML, then the assertion
  signed (`sign: :none`: not): correctly signed, but not what it should be.
  """
  def edited_response(opts, edit) do
    {sign, opts} = Keyword.pop(opts, :sign, :assertion)
    xml = Keyword.put(opts, :sign, :none) |> response() |> Base.decode64!() |> edit.()
    if sign == :none, do: Base.encode64(xml), else: Base.encode64(sign(xml, "Assertion"))
  end

  @doc """
  `xml` with an enveloped signature (exclusive C14N, RSA with SHA-256) in
  its element `name`, by the key in fixture `key_file`.
  """
  def sign(xml, name, key_file \\ "idp-rsa.key") do
    {:ok, key} = Certificates.private_key(fixture(key_file))
    [tag, id] = Regex.run(~r/<\w+:#{name} [^>]*?\bID="([^"]+)"[^>]*>/, xml)
    {:ok, root} = XML.parse(xml)
    element = if root.name == name, do: root, else: XML.child(root, @assertion, name)
    digest = :sha256 |> :crypto.hash(C14N.canonicalize(element)) |> Base.encode64()

    signed_info =
      ~s(<ds:SignedInfo>) <>
        ~s(<ds:CanonicalizationMethod Algorithm="http://www.w3.org/2001/10/xml-exc-c14n#"/>) <>
        ~s(<ds:SignatureMethod Algorithm="http://www.w3.org/2001/04/xmldsig-more#rsa-sha256"/>) <>
        ~s(<ds:Reference URI="##{id}"><ds:Transforms>) <>
        ~s(<ds:Transform Algorithm="http://www.w3.org/2000/09/xmldsig#enveloped-signature"/>) <>
        ~s(<ds:Transform Algorithm="http://www.w3.org/2001/10/xml-exc-c14n#"/></ds:Transforms>) <>
        ~s(<ds:DigestMethod Algorithm="http://www.w3.org/2001/04/xmlenc#sha256"/>) <>
        ~s(<ds:DigestValue>#{digest}</ds:DigestValue></ds:Reference></ds:SignedInfo>)

    {:ok, wrapper} = XML.parse(signature(signed_info))

    value =
      wrapper |> XML.child(@ds, "SignedInfo") |> C14N.canonicalize() |> Certificates.sign(key)

    value = "<ds:SignatureValue>#{Base.encode64(value)}</ds:SignatureValue>"
    String.replace(xml, tag, tag <> signature(signed_info <> value), global: false)
  end

  defp signature(inner),
    do: ~s(<ds:Signature xmlns:ds="#{@ds}">#{inner}</ds:Signature>)
end
