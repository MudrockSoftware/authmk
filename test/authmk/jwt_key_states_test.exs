defmodule Authmk.JWTKeyStatesTest do
  # Keys an admin manages: rotated by hand, made passive, then disabled.
  use Authmk.EmulationCase, async: true

  alias Authmk.Plugins.JWT

  defmodule Auth do
    use Authmk,
      otp_app: :authmk,
      repo: Authmk.Test.Repo,
      base_url: "http://localhost:4000",
      background: :inline,
      rate_limit: [enabled: false],
      plugins: [
        Authmk.Plugins.EmailPassword,
        {Authmk.Plugins.JWT, key_states: true, tenants: true}
      ]
  end

  defmodule PlainAuth do
    use Authmk,
      otp_app: :authmk,
      repo: Authmk.Test.Repo,
      base_url: "http://localhost:4000",
      background: :inline,
      rate_limit: [enabled: false],
      plugins: [Authmk.Plugins.EmailPassword, Authmk.Plugins.JWT]
  end

  @moduletag auth: Auth

  defp token(tenant, sub) do
    config = Auth.config()
    {:ok, base_url} = Authmk.BaseURL.resolve(config, nil)
    ctx = %{Authmk.Context.new(config) | base_url: base_url, tenant: tenant}
    exp = System.system_time(:second) + 60
    claims = %{"sub" => sub, "iss" => base_url, "aud" => base_url, "exp" => exp}
    {:ok, token} = JWT.sign_claims(ctx, claims)
    token
  end

  defp kid(token), do: JOSE.JWS.peek_protected(token) |> JSON.decode!() |> Map.fetch!("kid")

  test "rotate, make passive, disable" do
    # Made up front, before any token.
    assert {:ok, first} = JWT.rotate_key(Auth, tenant: "acme")

    assert [%{kid: ^first, state: "active", published: true}] =
             JWT.list_keys(Auth, tenant: "acme")

    assert JWT.list_keys(Auth, tenant: "globex") == []

    old = token("acme", "ada")
    assert kid(old) == first

    # A new key signs; the old one still verifies.
    assert {:ok, second} = JWT.rotate_key(Auth, tenant: "acme")
    assert kid(token("acme", "ada")) == second
    assert {:ok, _claims} = JWT.verify(Auth, old, tenant: "acme")

    # Passive: no longer signs, still verifies.
    assert :ok = JWT.set_key_state(Auth, second, "passive", tenant: "acme")
    refute kid(token("acme", "ada")) == second

    assert %{state: "passive", published: true} =
             Enum.find(JWT.list_keys(Auth, tenant: "acme"), &(&1.kid == second))

    # Disabled: its tokens no longer verify, and the JWKS drops it.
    assert :ok = JWT.set_key_state(Auth, first, "disabled", tenant: "acme")
    assert {:error, _invalid} = JWT.verify(Auth, old, tenant: "acme")

    assert %{published: false} =
             Enum.find(JWT.list_keys(Auth, tenant: "acme"), &(&1.kid == first))

    # Keys of another tenant can't be reached.
    assert {:error, %{code: :key_not_found}} =
             JWT.set_key_state(Auth, second, "disabled", tenant: "globex")
  end

  @tag auth: PlainAuth
  test "without key_states or tenants: keys rotate, but have no states to set" do
    assert JWT.list_keys(PlainAuth) == []
    assert {:ok, first} = JWT.rotate_key(PlainAuth)
    assert {:ok, second} = JWT.rotate_key(PlainAuth)

    keys = JWT.list_keys(PlainAuth)
    assert Enum.sort(Enum.map(keys, & &1.kid)) == Enum.sort([first, second])
    assert Enum.all?(keys, &(&1.state == "active" and &1.published))

    # Only algorithms the plugin is set up for.
    assert {:error, %{code: :algorithm_not_enabled}} =
             JWT.rotate_key(PlainAuth, algorithm: "RS256")

    assert_raise ArgumentError, ~r/key_states: true/, fn ->
      JWT.set_key_state(PlainAuth, first, "disabled")
    end

    assert Enum.all?(JWT.list_keys(PlainAuth), & &1.published)
  end
end
