defmodule Authmk.Plugins.JWT do
  @moduledoc """
  JWTs from sessions, for services that verify tokens on their own (with
  the JWKS) instead of calling your app.

      use Authmk, plugins: [{Authmk.Plugins.JWT, algorithm: "ES256", expires_in: 900}], ...

  | Method | Path | Session |
  |---|---|---|
  | GET | `/token` | required |
  | GET | `/jwks` (`jwks_path`) | none |

  `GET /token` answers with `%{token: jwt}` for the signed-in user, and
  `GET /get-session` carries one in the `set-auth-jwt` header too. Tokens
  have `iss` and `aud` (the base URL unless set), `sub` (the user's id),
  `iat`, `exp` and, by default, the user's public fields; change them with
  `define_payload` and `get_subject`.

  Keys are made on first use and stored with the private half encrypted
  (`encrypt_private_keys`). With `rotation_interval`, a new key takes over
  after that many seconds, and old keys stay in the JWKS for `grace_period`
  so the tokens they signed still verify. With `sign` and
  `remote_jwks_url`, keys live somewhere else (a KMS).

  With `extra_algorithms`, other plugins may ask for a token signed with
  one of those instead of `algorithm` (the OAuth provider does, for clients
  with their own `signing_algorithm`). With `tenants: true`, each tenant
  (`Authmk.Context`'s `tenant`) has its own keys, and `/jwks` lists only the
  keys of the request's tenant.

  Check tokens in Elixir with `verify/2`.

  Manage keys with `list_keys/2`, `rotate_key/2` (a new key signs from now
  on; older ones still verify) and, with `key_states: true`,
  `set_key_state/4`. A key made passive stops signing at once (a new one
  takes over) but stays in the JWKS until disabled.

  ## Options

  #{NimbleOptions.docs(Authmk.Plugins.JWT.Options.schema())}
  """

  use Authmk.Plugin

  alias Authmk.{BaseURL, Context, Endpoint, Error, Serializer}
  alias Authmk.OAuth.HTTP
  alias Authmk.Plugins.JWT.{Keys, Options}
  alias Authmk.Storage.ETS

  @header "set-auth-jwt"
  @clock_skew 60
  @remote_cache_ttl 3600

  @impl true
  def init(opts) do
    opts = NimbleOptions.validate!(opts, Options.schema())

    cond do
      opts[:remote_jwks_url] && is_nil(opts[:sign]) ->
        raise ArgumentError,
              "Authmk.Plugins.JWT: remote_jwks_url needs `sign`, to sign with the remote keys"

      opts[:extra_algorithms] != [] and (opts[:sign] || opts[:remote_jwks_url]) ->
        raise ArgumentError,
              "Authmk.Plugins.JWT: extra_algorithms needs keys made here, not `sign` or remote_jwks_url"

      opts[:tenants] && opts[:remote_jwks_url] ->
        raise ArgumentError,
              "Authmk.Plugins.JWT: tenants needs keys made here, not remote_jwks_url"

      true ->
        opts
    end
  end

  @impl true
  def schema(opts) do
    tenant = if opts[:tenants], do: [tenant: [type: :string, index: true, input: false]], else: []
    state = if opts[:key_states], do: [state: [type: :string, input: false]], else: []

    %{
      jwks: [
        plural: "jwks",
        fields:
          [
            public_key: [type: :text, required: true, input: false],
            private_key: [
              type: :text,
              required: true,
              returned: false,
              redact: true,
              input: false
            ],
            algorithm: [type: :string, required: true, input: false]
          ] ++ tenant ++ state
      ]
    }
  end

  @impl true
  def endpoints(opts) do
    token =
      Endpoint.new(
        name: :jwt_token,
        method: :get,
        path: "/token",
        handler: {__MODULE__, :token},
        session: :required
      )

    jwks =
      Endpoint.new(
        name: :jwks,
        method: :get,
        path: opts[:jwks_path] || "/jwks",
        handler: {__MODULE__, :jwks},
        cors: true
      )

    if opts[:remote_jwks_url], do: [token], else: [token, jwks]
  end

  # Sessions read through get-session come with a token.
  @impl true
  def on_response(conn, %Context{endpoint: %{name: :get_session}, session: %{}, user: %{}} = ctx) do
    case issue(ctx) do
      {:ok, token} ->
        conn
        |> Plug.Conn.put_resp_header(@header, token)
        |> Plug.Conn.put_resp_header("access-control-expose-headers", @header)

      {:error, _error} ->
        conn
    end
  end

  def on_response(conn, _ctx), do: conn

  @doc false
  def token(ctx) do
    with {:ok, token} <- issue(ctx), do: {:ok, %{token: token}, ctx}
  end

  @doc false
  def jwks(ctx) do
    keys = ctx |> Keys.published(opts(ctx)) |> Enum.map(&Keys.jwks_entry/1)
    {:ok, %{keys: keys}, ctx}
  end

  @doc """
  Checks a token from this app: signed by one of its published keys (or the
  remote JWKS) with one of its algorithms, not expired, and with the
  expected issuer and audience. Returns the claims.

  With `tenants: true`, pass the `tenant:` whose keys signed it.
  """
  @spec verify(module(), String.t(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def verify(auth, token, verify_opts \\ []) do
    config = auth.config()

    ctx = %{
      Context.new(config)
      | base_url: server_base_url(config),
        tenant: verify_opts[:tenant]
    }

    opts = opts(ctx)

    with {:ok, claims} <- verified_claims(ctx, token),
         :ok <- check_claims(ctx, opts, claims) do
      {:ok, claims}
    else
      _invalid -> {:error, Error.custom(:invalid_jwt, 401, "The token isn't valid")}
    end
  end

  @doc """
  Imports a signing key from another system, so tokens keep their
  signatures' key: `key` is a private JWK (a map) or a PEM. `opts`:
  `:algorithm` (default the plugin's `algorithm`; the key must suit it) and,
  with `tenants: true`, `:tenant`. The key gets a new `kid` and becomes the
  one that signs, until it is rotated out like the others.

  Returns `{:ok, kid}`, or `{:error, %Authmk.Error{code: :invalid_key}}`.
  """
  @spec import_key(module(), map() | String.t(), keyword()) ::
          {:ok, String.t()} | {:error, Error.t()}
  def import_key(auth, key, import_opts \\ []) do
    config = auth.config()
    ctx = %{Context.new(config) | base_url: server_base_url(config), tenant: import_opts[:tenant]}
    opts = opts(ctx)
    algorithm = import_opts[:algorithm] || opts[:algorithm]
    invalid = {:error, Error.custom(:invalid_key, 400, "The key can't sign with this algorithm")}

    with true <- algorithm in all_algorithms(opts) and is_nil(opts[:remote_jwks_url]),
         {:ok, jwk} <- read_key(key),
         {:ok, stored} <- Keys.import(ctx, opts, jwk, algorithm) do
      {:ok, stored.id}
    else
      _invalid -> invalid
    end
  end

  @doc """
  The keys: `%{kid:, algorithm:, state:, inserted_at:, published:}`,
  newest first. `state` is `"active"`, `"passive"` or `"disabled"`;
  `published` says whether the JWKS lists it. `opts`: `:tenant`.
  """
  @spec list_keys(module(), keyword()) :: [map()]
  def list_keys(auth, list_opts \\ []) do
    ctx = key_context(auth, list_opts)
    opts = opts(ctx)
    published = ctx |> Keys.published(opts) |> MapSet.new(& &1.id)

    for key <- opts[:key_store].list(ctx) do
      %{
        kid: key.id,
        algorithm: key.algorithm,
        state: Keys.state(key),
        inserted_at: key.inserted_at,
        published: MapSet.member?(published, key.id)
      }
    end
  end

  @doc """
  Makes a new key for `:algorithm` (default the plugin's `algorithm`): it
  signs from now on, older keys keep verifying until rotated out, made
  passive or disabled. Use it to make a tenant's keys up front too.
  `opts`: `:algorithm`, `:tenant`. Returns `{:ok, kid}`.
  """
  @spec rotate_key(module(), keyword()) :: {:ok, String.t()} | {:error, Error.t()}
  def rotate_key(auth, rotate_opts \\ []) do
    ctx = key_context(auth, rotate_opts)
    opts = opts(ctx)
    algorithm = rotate_opts[:algorithm] || opts[:algorithm]

    with true <- algorithm in all_algorithms(opts) and is_nil(opts[:remote_jwks_url]),
         {:ok, key} <- Keys.create(ctx, opts, algorithm) do
      {:ok, key.id}
    else
      _invalid ->
        {:error, Error.custom(:algorithm_not_enabled, 400, "No keys for this algorithm")}
    end
  end

  @doc """
  Sets a key's state (needs `key_states: true`): `"active"`, `"passive"`
  or `"disabled"`. `opts`: `:tenant`. Returns `:ok`, or
  `{:error, %Authmk.Error{code: :key_not_found}}`.
  """
  @spec set_key_state(module(), String.t(), String.t(), keyword()) :: :ok | {:error, Error.t()}
  def set_key_state(auth, kid, state, state_opts \\ [])
      when state in ~w(active passive disabled) do
    ctx = key_context(auth, state_opts)
    opts = opts(ctx)

    unless opts[:key_states],
      do: raise(ArgumentError, "Authmk.Plugins.JWT needs key_states: true for key states")

    with %{} = key <- Enum.find(opts[:key_store].list(ctx), &(&1.id == kid)),
         {:ok, _key} <- opts[:key_store].update(ctx, key.id, %{state: state}) do
      :ok
    else
      _missing -> {:error, Error.custom(:key_not_found, 404, "No such key")}
    end
  end

  defp key_context(auth, key_opts) do
    config = auth.config()
    %{Context.new(config) | base_url: server_base_url(config), tenant: key_opts[:tenant]}
  end

  defp read_key(key) do
    case key do
      %{} -> {:ok, JOSE.JWK.from_map(key)}
      pem when is_binary(pem) -> {:ok, JOSE.JWK.from_pem(pem)}
    end
  rescue
    _invalid -> :error
  end

  @doc false
  # The claims of a token signed by one of this app's keys, with no check
  # of what they say: for plugins with their own rules (the OAuth provider).
  @spec verified_claims(Context.t(), String.t()) :: {:ok, map()} | :error
  def verified_claims(ctx, token) when is_binary(token) do
    opts = opts(ctx)

    with {:ok, kid} <- kid(token),
         {:ok, jwk, algorithm} <- verification_key(ctx, opts, kid),
         {true, %JOSE.JWT{fields: claims}, _jws} <-
           JOSE.JWT.verify_strict(jwk, [algorithm], token) do
      {:ok, claims}
    else
      _invalid -> :error
    end
  rescue
    _malformed -> :error
  end

  def verified_claims(_ctx, _token), do: :error

  @doc false
  # Signs `claims` as they are, with this app's current key for
  # `algorithm` (one of `algorithms/1`; `nil` for the default).
  # `header` adds JOSE header fields, like `typ`.
  @spec sign_claims(Context.t(), map(), map(), String.t() | nil) ::
          {:ok, String.t()} | {:error, Error.t()}
  def sign_claims(ctx, claims, header \\ %{}, algorithm \\ nil) do
    opts = opts(ctx)
    algorithm = algorithm || opts[:algorithm]

    if algorithm in all_algorithms(opts),
      do: sign(ctx, opts, claims, header, algorithm),
      else: raise(ArgumentError, "Authmk.Plugins.JWT has no #{inspect(algorithm)} keys")
  end

  @doc false
  # The default signing algorithm, for metadata.
  @spec algorithm(Context.t()) :: String.t()
  def algorithm(ctx), do: opts(ctx)[:algorithm]

  @doc false
  # Every algorithm tokens may be signed with: the default first.
  @spec algorithms(Context.t()) :: [String.t()]
  def algorithms(ctx), do: all_algorithms(opts(ctx))

  defp all_algorithms(opts), do: Enum.uniq([opts[:algorithm] | opts[:extra_algorithms]])

  @doc false
  @spec jwks_url(Context.t()) :: String.t()
  def jwks_url(ctx) do
    opts = opts(ctx)
    opts[:remote_jwks_url] || Authmk.URL.endpoint(ctx, opts[:jwks_path] || "/jwks")
  end

  @doc false
  # A token for the context's user and session, for plugins that hand out
  # tokens (device authorization).
  def issue(%Context{user: user, session: session} = ctx) do
    opts = opts(ctx)
    now = System.system_time(:second)
    subject = %{user: user, session: session}

    claims =
      ctx
      |> payload(opts, subject)
      |> Map.merge(%{
        "sub" =>
          to_string(if(opts[:get_subject], do: opts[:get_subject].(subject), else: user.id)),
        "iss" => issuer(ctx, opts),
        "aud" => audience(ctx, opts),
        "iat" => now,
        "exp" => now + opts[:expires_in]
      })

    sign(ctx, opts, claims, %{}, opts[:algorithm])
  end

  defp payload(ctx, opts, subject) do
    if opts[:define_payload],
      do:
        subject
        |> opts[:define_payload].()
        |> Map.new(fn {key, value} -> {to_string(key), value} end),
      else: ctx |> Serializer.user(subject.user) |> JSON.encode!() |> JSON.decode!()
  end

  defp sign(ctx, opts, claims, header, algorithm) do
    case opts[:sign] do
      nil ->
        with {:ok, key} <- Keys.current(ctx, opts, algorithm) do
          jwk = Keys.private_jwk(ctx, key, opts)
          header = Map.merge(header, %{"alg" => algorithm, "kid" => key.id})

          {_alg, token} =
            jwk
            |> JOSE.JWT.sign(header, claims)
            |> JOSE.JWS.compact()

          {:ok, token}
        end

      sign ->
        {:ok, sign.(claims, ctx)}
    end
  end

  defp kid(token) do
    case token |> JOSE.JWS.peek_protected() |> JSON.decode!() do
      %{"kid" => kid} when is_binary(kid) -> {:ok, kid}
      _no_kid -> :error
    end
  end

  defp verification_key(ctx, opts, kid) do
    entries =
      case opts[:remote_jwks_url] do
        nil -> ctx |> Keys.published(opts) |> Enum.map(&Keys.jwks_entry/1)
        url -> remote_keys(ctx, url)
      end

    # A key verifies only with its own algorithm, and only with one of ours.
    with %{} = entry <- Enum.find(entries, &(&1["kid"] == kid)),
         algorithm = entry["alg"] || opts[:algorithm],
         true <- algorithm in all_algorithms(opts) do
      {:ok, JOSE.JWK.from_map(entry), algorithm}
    else
      _unknown -> :error
    end
  end

  # The remote JWKS, cached for an hour.
  defp remote_keys(%Context{config: config} = ctx, url) do
    table = [table: ETS.table(config.auth)]
    key = "jwt-remote-jwks:" <> url

    case ETS.get(table, key) do
      nil -> fetch_remote_keys(ctx, table, key, url)
      json -> JSON.decode!(json)
    end
  end

  defp fetch_remote_keys(ctx, table, key, url) do
    case HTTP.get(ctx, url) do
      {:ok, 200, %{"keys" => keys}} when is_list(keys) ->
        :ok = ETS.put(table, key, JSON.encode!(keys), @remote_cache_ttl)
        keys

      _failed ->
        []
    end
  end

  defp check_claims(ctx, opts, claims) do
    now = System.system_time(:second)
    expected_audiences = List.wrap(audience(ctx, opts))

    if is_integer(claims["exp"]) and claims["exp"] > now - @clock_skew and
         claims["iss"] == issuer(ctx, opts) and
         Enum.any?(List.wrap(claims["aud"]), &(&1 in expected_audiences)),
       do: :ok,
       else: :error
  end

  # With dynamic base URLs, set `issuer` and `audience`: tokens can't name
  # every host.
  defp server_base_url(config) do
    case BaseURL.resolve(config, nil) do
      {:ok, base_url} -> base_url
      _none -> nil
    end
  end

  defp issuer(%Context{base_url: base_url}, opts), do: opts[:issuer] || base_url
  defp audience(%Context{base_url: base_url}, opts), do: opts[:audience] || base_url

  defp opts(ctx), do: Context.plugin_opts(ctx, __MODULE__)
end
