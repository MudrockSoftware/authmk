defmodule Authmk.Plugins.OAuthProvider do
  @moduledoc """
  Makes your app an OAuth 2.1 authorization server and OpenID Connect
  provider: other apps sign their users in with your accounts ("Sign in
  with Acme") and get tokens for your APIs.

      use Authmk,
        plugins: [
          Authmk.Plugins.EmailPassword,
          {Authmk.Plugins.JWT, algorithm: "RS256"},
          {Authmk.Plugins.OAuthProvider, login_page: "/sign-in", consent_page: "/consent"}
        ],
        ...

  It needs `Authmk.Plugins.JWT`, whose keys sign ID tokens. Most OpenID
  Connect clients expect RS256.

  | Method | Path | Session |
  |---|---|---|
  | GET | `/.well-known/openid-configuration` | none |
  | GET | `/.well-known/oauth-authorization-server` | none |
  | GET | `/oauth2/authorize` | optional |
  | POST | `/oauth2/continue` | required |
  | POST | `/oauth2/consent` | required |
  | POST | `/oauth2/token` | none (client authentication) |
  | POST | `/oauth2/introspect` | none (client authentication) |
  | POST | `/oauth2/revoke` | none (client authentication) |
  | GET, POST | `/oauth2/userinfo` | none (access token) |
  | POST | `/oauth2/register` | optional (`allow_dynamic_client_registration`) |
  | POST | `/oauth2/create-client` | required |
  | GET | `/oauth2/get-client`, `/oauth2/get-clients` | required |
  | POST | `/oauth2/update-client`, `/oauth2/delete-client` | required |
  | POST | `/oauth2/client/rotate-secret` | required |
  | GET | `/oauth2/public-client` | none |
  | GET | `/oauth2/get-consents` | required |
  | POST | `/oauth2/revoke-consent` | required |

  ## The flow

  A client sends the user to `/oauth2/authorize` (authorization code with
  PKCE; S256 only). If they aren't signed in, they go to your `login_page`
  with `client_id` and `oauth_query`; after signing in, your page posts
  `oauth_query` to `/oauth2/continue` and follows the `url` it gets. If
  they haven't agreed to the scopes yet, your `consent_page` gets
  `client_id`, `scope` and `oauth_query`, shows what the client asks for
  (`/oauth2/public-client`), and posts `accept` to `/oauth2/consent`. The
  client then trades the code at `/oauth2/token`.

  `oauth_query` is signed and expires after 10 minutes, so the request
  can't be changed on the way. Tokens, codes and client secrets are stored
  hashed. Refresh tokens (scope `offline_access`) rotate on every use; see
  `refresh_token_reuse_interval`.

  Register clients from server code with `create_client/3`, or let users
  do it with the client endpoints. Check access tokens in your APIs with
  `verify_access_token/3`.

  ## Tenants

  One app can be the provider for several tenants (organizations, or
  realms of your own), each with its own clients, issuer and signing keys.
  Set authmk's `tenant` option to find a request's tenant, and:

      {Authmk.Plugins.JWT, algorithm: "RS256", tenants: true},
      {Authmk.Plugins.OAuthProvider,
       tenants: true,
       issuer: &MyApp.Auth.issuer/1,
       endpoint_url: &MyApp.Auth.endpoint_url/2,
       login_page: &MyApp.Auth.login_page/1,
       consent_page: "/consent"}

  Clients then belong to a tenant (their `reference_id`), and requests find
  only their tenant's clients and tokens. Two tenants may each have a
  client with the same `client_id`. `issuer`, `endpoint_url` and the pages
  get the context, whose `tenant` says which one; serve the endpoints at
  your own paths by rewriting requests to authmk's before forwarding them.

  ## MCP servers

  MCP clients find and use this server on their own:

      {Authmk.Plugins.OAuthProvider,
       login_page: "/sign-in",
       consent_page: "/consent",
       resources: ["https://example.com/mcp"],
       allow_dynamic_client_registration: true,
       allow_unauthenticated_client_registration: true}

  Serve the discovery documents with `Authmk.Plug.WellKnown`, and protect
  the MCP route with `Authmk.Plug.RequireAccessToken` (`resource:` the MCP
  URL, `resource_metadata:` its metadata URL). A client without a token
  gets a 401 pointing at the metadata, finds this server, registers itself
  (from any origin: registration, token and user info allow CORS), and asks
  for a token for the MCP server's URL. For your own CLI tools, add
  `Authmk.Plugins.DeviceAuthorization`: they get tokens with the device code
  grant, with the same `resource`.

  ## Options

  #{NimbleOptions.docs(Authmk.Plugins.OAuthProvider.Options.schema())}
  """

  use Authmk.Plugin

  alias Authmk.{BaseURL, Context, Endpoint, Error, Store}
  alias Authmk.Plugins.{DeviceAuthorization, JWT}

  alias Authmk.Plugins.OAuthProvider.{
    Authorize,
    ClientEndpoints,
    Clients,
    Consents,
    FormPost,
    Introspection,
    Logout,
    Metadata,
    Options,
    PushedRequests,
    Schema,
    TokenEndpoint,
    Tokens,
    Userinfo
  }

  @device_grant "urn:ietf:params:oauth:grant-type:device_code"

  @impl true
  def init(opts) do
    opts =
      opts
      |> NimbleOptions.validate!(Options.schema())
      |> Keyword.update!(:resources, fn
        resources when is_function(resources, 0) -> resources.()
        resources -> resources
      end)

    cond do
      opts[:pairwise_secret] && byte_size(opts[:pairwise_secret]) < 32 ->
        raise ArgumentError,
              "Authmk.Plugins.OAuthProvider: pairwise_secret must be at least 32 bytes"

      opts[:tenants] && opts[:client_reference] ->
        raise ArgumentError,
              "Authmk.Plugins.OAuthProvider: with tenants, a client's reference_id is its tenant; drop client_reference"

      opts[:tenants] && opts[:client_id_metadata_documents] ->
        raise ArgumentError,
              "Authmk.Plugins.OAuthProvider: tenants doesn't support client_id_metadata_documents"

      true ->
        opts
    end
  end

  @impl true
  def depends_on, do: [JWT]

  # Tenants sign with their own keys, and device codes don't know tenants.
  @impl true
  def check_plugins(opts, plugins) do
    cond do
      not opts[:tenants] ->
        :ok

      not (plugins |> List.keyfind(JWT, 0) |> elem(1))[:tenants] ->
        raise ArgumentError,
              "Authmk.Plugins.OAuthProvider with tenants needs Authmk.Plugins.JWT with tenants: true"

      List.keymember?(plugins, DeviceAuthorization, 0) ->
        raise ArgumentError,
              "Authmk.Plugins.OAuthProvider: tenants doesn't support Authmk.Plugins.DeviceAuthorization"

      true ->
        :ok
    end
  end

  @impl true
  def schema(opts), do: Schema.models(opts)

  @impl true
  def endpoints(opts) do
    client_id = [client_id: [type: :string, required: true]]

    [
      endpoint(
        :openid_configuration,
        :get,
        "/.well-known/openid-configuration",
        {Metadata, :openid_configuration},
        cors: true
      ),
      endpoint(
        :oauth_authorization_server,
        :get,
        "/.well-known/oauth-authorization-server",
        {Metadata, :authorization_server},
        cors: true
      ),
      endpoint(:oauth2_authorize, :get, "/oauth2/authorize", {Authorize, :authorize},
        session: :optional
      ),
      endpoint(:oauth2_continue, :post, "/oauth2/continue", {Authorize, :continue},
        session: :required,
        params: [oauth_query: [type: :string, required: true]]
      ),
      endpoint(:oauth2_consent, :post, "/oauth2/consent", {Authorize, :consent},
        session: :required,
        params: [
          oauth_query: [type: :string, required: true],
          accept: [type: :boolean, required: true],
          scope: [type: :string]
        ]
      ),
      # These use no cookies, so there's no CSRF to stop, and browser apps on
      # any origin may call them.
      endpoint(:oauth2_token, :post, "/oauth2/token", {TokenEndpoint, :token},
        origin_check: false,
        cors: true,
        rate_limit: [window: 60, max: 60]
      ),
      endpoint(:oauth2_form_post, :get, "/oauth2/form-post", {FormPost, :render}, []),
      endpoint(:oauth2_end_session, :get, "/oauth2/end-session", {Logout, :end_session},
        session: :optional
      ),
      # Clients may post it too. Without an ID token from the session, the
      # user confirms on the logout page, so a cross-site post alone signs
      # no one out.
      endpoint(:oauth2_end_session_post, :post, "/oauth2/end-session", {Logout, :end_session},
        session: :optional,
        origin_check: false
      ),
      endpoint(
        :oauth2_end_session_confirm,
        :post,
        "/oauth2/end-session/confirm",
        {Logout, :confirm_end_session},
        session: :optional,
        params: [logout_query: [type: :string, required: true]]
      ),
      endpoint(:oauth2_par, :post, "/oauth2/par", {PushedRequests, :push}, origin_check: false),
      endpoint(:oauth2_introspect, :post, "/oauth2/introspect", {Introspection, :introspect},
        origin_check: false
      ),
      endpoint(:oauth2_revoke, :post, "/oauth2/revoke", {Introspection, :revoke},
        origin_check: false,
        cors: true
      ),
      endpoint(:oauth2_userinfo, :get, "/oauth2/userinfo", {Userinfo, :userinfo},
        origin_check: false,
        cors: true
      ),
      endpoint(:oauth2_userinfo_post, :post, "/oauth2/userinfo", {Userinfo, :userinfo},
        origin_check: false,
        cors: true
      ),
      endpoint(:oauth2_create_client, :post, "/oauth2/create-client", {ClientEndpoints, :create},
        session: :required
      ),
      endpoint(:oauth2_get_client, :get, "/oauth2/get-client", {ClientEndpoints, :get},
        session: :required,
        params: client_id
      ),
      endpoint(:oauth2_get_clients, :get, "/oauth2/get-clients", {ClientEndpoints, :list},
        session: :required
      ),
      endpoint(:oauth2_update_client, :post, "/oauth2/update-client", {ClientEndpoints, :update},
        session: :required,
        params: client_id ++ [update: [type: :map, required: true]]
      ),
      endpoint(:oauth2_delete_client, :post, "/oauth2/delete-client", {ClientEndpoints, :delete},
        session: :required,
        params: client_id
      ),
      endpoint(
        :oauth2_rotate_client_secret,
        :post,
        "/oauth2/client/rotate-secret",
        {ClientEndpoints, :rotate_secret},
        session: :required,
        params: client_id
      ),
      endpoint(:oauth2_public_client, :get, "/oauth2/public-client", {ClientEndpoints, :public},
        params: client_id
      ),
      endpoint(:oauth2_get_consents, :get, "/oauth2/get-consents", {Consents, :list},
        session: :required
      ),
      endpoint(:oauth2_revoke_consent, :post, "/oauth2/revoke-consent", {Consents, :revoke},
        session: :required,
        params: client_id
      )
    ] ++ registration(opts)
  end

  # Device codes (Authmk.Plugins.DeviceAuthorization) are for this server's
  # clients that have the device code grant, asking for scopes they may
  # have; unless the app checks clients itself with `validate_client`.
  @impl true
  def before_endpoint(endpoint, %Context{params: params} = ctx)
      when endpoint in [:device_code, :device_token] and is_binary(params.client_id) do
    if Context.plugin_opts(ctx, DeviceAuthorization)[:validate_client] do
      {:cont, ctx}
    else
      scope = if endpoint == :device_code, do: params.scope

      case check_device_client(ctx, params.client_id, scope) do
        :ok -> {:cont, ctx}
        code -> {:respond, {:json, 400, %{error: code}, ctx}}
      end
    end
  end

  def before_endpoint(_endpoint, ctx), do: {:cont, ctx}

  defp check_device_client(ctx, client_id, scope) do
    ctx = Context.put_private(ctx, :oauth_provider_plugin, __MODULE__)
    client = Clients.fetch(ctx, client_id)

    cond do
      is_nil(client) -> "invalid_client"
      @device_grant not in Clients.list(client.grant_types) -> "unauthorized_client"
      Enum.all?(Clients.list(scope), &(&1 in Clients.allowed_scopes(ctx, client))) -> :ok
      true -> "invalid_scope"
    end
  end

  # Back-channel logout. Called from any endpoint that ends sessions, so the
  # handler learns which plugin it serves from the context.
  @impl true
  def sessions_ended(user_id, sessions, ctx) do
    ctx = Context.put_private(ctx, :oauth_provider_plugin, __MODULE__)
    Logout.sessions_ended(ctx, user_id, sessions)
  end

  defp registration(opts) do
    if opts[:allow_dynamic_client_registration],
      do: [
        # Open to any origin, as MCP clients in browsers need; a session
        # counts only from trusted origins (see ClientEndpoints.register/1).
        endpoint(:oauth2_register, :post, "/oauth2/register", {ClientEndpoints, :register},
          session: :optional,
          origin_check: false,
          cors: true,
          rate_limit: [window: 60, max: 10]
        )
      ],
      else: []
  end

  defp endpoint(name, method, path, handler, opts),
    do: Endpoint.new([name: name, method: method, path: path, handler: handler] ++ opts)

  @doc """
  Registers a client from server code. `metadata` uses RFC 7591's names
  (`"redirect_uris"`, `"client_name"`, `"token_endpoint_auth_method"`...).

  Options: `:user_id` and `:reference_id` (an organization) own it;
  `skip_consent: true` for your own first-party apps, and `:client_id` to
  choose their id (to list it in `trusted_clients`), and `:client_secret`
  to keep a confidential client's secret from another system (16 to 255
  characters; stored hashed like the others). With `tenants`, pass
  the client's tenant as `:tenant` (it becomes its `reference_id`); a
  `client_id` taken in that tenant gives `invalid_client_metadata`.

  Returns the client's registration, with `client_secret` (for
  confidential clients), which is never shown again.
  """
  @spec create_client(module(), map(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def create_client(auth, metadata, opts \\ []) do
    ctx = server_ctx(auth, opts[:tenant])

    owner =
      Map.new(
        Keyword.take(opts, [:user_id, :reference_id, :skip_consent, :client_id, :client_secret])
      )

    case Clients.create(ctx, metadata, owner) do
      {:ok, client, secret} -> {:ok, Clients.to_metadata(client, secret)}
      {:error, code, description} -> {:error, Clients.error(code, description)}
      {:error, %Error{} = error} -> {:error, error}
    end
  end

  @doc """
  A client by `client_id`, enabled or not: its registration (no secret)
  with `id`, `disabled`, `skip_consent`, `reference_id`, `user_id` and
  `updated_at`. `nil` if there's none. With `tenants`, pass the `tenant:`.
  """
  @spec get_client(module(), String.t(), keyword()) :: map() | nil
  def get_client(auth, client_id, opts \\ []) do
    case Clients.get_any(server_ctx(auth, opts[:tenant]), client_id) do
      nil -> nil
      client -> Clients.to_admin(client)
    end
  end

  @doc """
  Every client (of the `tenant:`, with `tenants`), newest first, as
  `get_client/3` returns them.
  """
  @spec list_clients(module(), keyword()) :: [map()]
  def list_clients(auth, opts \\ []),
    do: auth |> server_ctx(opts[:tenant]) |> Clients.all() |> Enum.map(&Clients.to_admin/1)

  @doc """
  Changes a client. `metadata` uses RFC 7591's names, like
  `create_client/3`; what it leaves out stays, and so does the client's
  kind (`token_endpoint_auth_method`). Options: `:disabled` (a disabled
  client can't sign anyone in or get tokens), `:skip_consent`, and with
  `tenants` the `:tenant`.

  Returns `{:ok, client}` as `get_client/3` does, or `{:error, error}`
  (`:client_not_found`, `:invalid_client_metadata`...).
  """
  @spec update_client(module(), String.t(), map(), keyword()) ::
          {:ok, map()} | {:error, Error.t()}
  def update_client(auth, client_id, metadata, opts \\ []) do
    ctx = server_ctx(auth, opts[:tenant])
    flags = opts |> Keyword.take([:disabled, :skip_consent]) |> Map.new()

    with {:ok, client} <- find_client(ctx, client_id),
         {:ok, client} <- change_metadata(ctx, client, metadata),
         {:ok, client} <- change_flags(ctx, client, flags) do
      {:ok, Clients.to_admin(client)}
    end
  end

  @doc """
  A new secret for a confidential client: `{:ok, secret}`, shown only now.
  The old one stops working at once. `{:error, error}` for public clients
  (`:invalid_client_metadata`) and unknown ones. With `tenants`, pass the
  `tenant:`.
  """
  @spec rotate_client_secret(module(), String.t(), keyword()) ::
          {:ok, String.t()} | {:error, Error.t()}
  def rotate_client_secret(auth, client_id, opts \\ []) do
    ctx = server_ctx(auth, opts[:tenant])

    with {:ok, client} <- find_client(ctx, client_id) do
      case Clients.rotate_secret(ctx, client) do
        {:ok, _client, secret} -> {:ok, secret}
        {:error, code, description} -> {:error, Clients.error(code, description)}
        {:error, error} -> {:error, error}
      end
    end
  end

  @doc """
  Deletes a client, with its consents, codes and tokens. With `tenants`,
  pass the `tenant:`. `:ok`, or `{:error, %Authmk.Error{code:
  :client_not_found}}`.
  """
  @spec delete_client(module(), String.t(), keyword()) :: :ok | {:error, Error.t()}
  def delete_client(auth, client_id, opts \\ []) do
    ctx = server_ctx(auth, opts[:tenant])

    with {:ok, client} <- find_client(ctx, client_id),
         {:ok, _client} <- Store.delete(ctx, :oauth_client, client) do
      :ok = Clients.forget(ctx, client)
    end
  end

  defp find_client(ctx, client_id) when is_binary(client_id) do
    case Clients.get_any(ctx, client_id) do
      nil -> {:error, Error.custom(:client_not_found, 404, "No such client")}
      client -> {:ok, client}
    end
  end

  defp find_client(_ctx, _client_id),
    do: {:error, Error.custom(:client_not_found, 404, "No such client")}

  defp change_metadata(_ctx, client, metadata) when metadata == %{}, do: {:ok, client}

  defp change_metadata(ctx, client, metadata) do
    case Clients.update(ctx, client, metadata) do
      {:ok, client} -> {:ok, client}
      {:error, code, description} -> {:error, Clients.error(code, description)}
      {:error, error} -> {:error, error}
    end
  end

  defp change_flags(_ctx, client, flags) when flags == %{}, do: {:ok, client}

  defp change_flags(ctx, client, flags) do
    with {:ok, updated} <- Store.update(ctx, :oauth_client, client, flags, :internal) do
      :ok = Clients.forget(ctx, client)
      {:ok, updated}
    end
  end

  @doc """
  The clients a user has agreed to: a list of maps with `client_id`,
  `client_name`, `client_uri`, `logo_uri`, `scopes`, `created_at` and
  `updated_at`, newest first. With `tenants`, pass the `tenant:` to look in.
  Signed-in users get their own from `GET /oauth2/get-consents`.
  """
  @spec list_consents(module(), term(), keyword()) :: [map()]
  def list_consents(auth, user_id, opts \\ []),
    do: Consents.for_user(server_ctx(auth, opts[:tenant]), user_id)

  @doc """
  Takes back a user's consent to a client (by `client_id`): the client must
  ask again, and every token it holds for the user ends. With `tenants`,
  pass the `tenant:`. Signed-in users do it with
  `POST /oauth2/revoke-consent`.
  """
  @spec revoke_consent(module(), term(), String.t(), keyword()) :: :ok | {:error, Error.t()}
  def revoke_consent(auth, user_id, client_id, opts \\ []),
    do: Consents.revoke_for(server_ctx(auth, opts[:tenant]), user_id, client_id)

  @doc """
  What a consent page shows about a client: `client_name`, `client_uri`,
  `logo_uri`, `tos_uri`, `policy_uri` and `contacts`. `nil` for unknown or
  disabled clients. With `tenants`, pass the `tenant:` to look in.
  """
  @spec public_client(module(), String.t(), keyword()) :: map() | nil
  def public_client(auth, client_id, opts \\ []),
    do: ClientEndpoints.public_details(server_ctx(auth, opts[:tenant]), client_id)

  @doc """
  Checks an access token, for your APIs (resource servers in the same app;
  others use `/oauth2/introspect`, or the JWKS for resource tokens).

  Options: `scopes:` it must have, `resource:` it must be for, and
  `dpop_jkt:` the thumbprint of the key a DPoP proof showed (a DPoP-bound
  token is refused without it, and a plain one with it). With `tenants`,
  `tenant:` the token must belong to (`nil`: no tenant).

  Returns `{:ok, %{client_id:, user_id:, scopes:, resource:, reference_id:,
  expires_at:, session_id:}}` (no user for client credentials tokens), or
  `{:error, %Authmk.Error{}}` with code `:invalid_token` or
  `:insufficient_scope`.
  """
  @spec verify_access_token(module(), String.t(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def verify_access_token(auth, token, opts \\ []) do
    ctx = server_ctx(auth, opts[:tenant])

    with {access, client} <- Tokens.find_access(ctx, token),
         :ok <- check_resource(opts[:resource], access.resource),
         :ok <- check_binding(access.dpop_jkt, opts[:dpop_jkt]),
         scopes = Clients.list(access.scopes),
         true <- Enum.all?(opts[:scopes] || [], &(&1 in scopes)) || :insufficient_scope do
      {:ok,
       %{
         client_id: client.client_id,
         user_id: access.user_id,
         scopes: scopes,
         resource: access.resource,
         reference_id: access.reference_id,
         expires_at: access.expires_at,
         session_id: access.session_id
       }}
    else
      :insufficient_scope ->
        {:error, Error.custom(:insufficient_scope, 403, "The token lacks a scope")}

      nil ->
        {:error, Error.custom(:invalid_token, 401, "The token is invalid or expired")}
    end
  end

  # The key a DPoP-bound token is tied to; plain tokens, none.
  defp check_binding(jkt, jkt), do: :ok
  defp check_binding(_bound, _shown), do: nil

  defp check_resource(nil, _resource), do: :ok
  defp check_resource(resource, resource), do: :ok
  defp check_resource(_wanted, _resource), do: nil

  defp server_ctx(auth, tenant) do
    config = auth.config()

    base_url =
      case BaseURL.resolve(config, nil) do
        {:ok, base_url} -> base_url
        _dynamic -> nil
      end

    %{Context.new(config) | base_url: base_url, tenant: tenant}
    |> Context.put_private(:oauth_provider_plugin, __MODULE__)
  end
end
