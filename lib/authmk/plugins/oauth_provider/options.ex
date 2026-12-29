defmodule Authmk.Plugins.OAuthProvider.Options do
  @moduledoc false

  @day 24 * 60 * 60

  def schema do
    NimbleOptions.new!(
      login_page: [
        type: {:or, [:string, {:fun, 1}]},
        required: true,
        doc:
          "Your sign-in page. Sign-ins for apps are sent there with `client_id` and `oauth_query`; after signing in, post `oauth_query` to `/oauth2/continue`. A function of the context gives a page per request (per tenant)."
      ],
      consent_page: [
        type: {:or, [:string, {:fun, 1}]},
        required: true,
        doc:
          "Your consent page, sent `client_id`, `scope` and `oauth_query`; it posts the user's answer to `/oauth2/consent`. A string, or a function of the context."
      ],
      scopes: [
        type: {:list, :string},
        default: ["openid", "profile", "email", "offline_access"],
        doc: "Scopes clients may ask for."
      ],
      logout_page: [
        type: {:or, [:string, {:fun, 1}]},
        doc:
          "Your page asking users to confirm signing out, for `/oauth2/end-session` requests that can't prove they come from the user's session. It gets `client_id` and `logout_query`, and posts `logout_query` to `/oauth2/end-session/confirm`. A string, or a function of the context."
      ],
      resources: [
        type: {:or, [{:list, :string}, {:fun, 0}]},
        default: [],
        doc:
          "APIs clients may ask tokens for, with the `resource` parameter (RFC 8707). Their tokens are JWTs (RFC 9068) with the resource as audience, which the API can check on its own with the JWKS. A function of no arguments is called when the auth module starts, for URLs from runtime config."
      ],
      pairwise_secret: [
        type: :string,
        doc:
          "Enables pairwise subject identifiers: clients registered with `subject_type: \"pairwise\"` see a different `sub` for the same user than other sites, so they can't link users. At least 32 bytes; changing it changes every pairwise `sub`."
      ],
      issuer: [
        type: {:or, [:string, {:fun, 1}]},
        doc:
          "The issuer identifier. Default: the base URL and path. A function of the context gives one per tenant (`ctx.tenant`); tokens, discovery and logout use it. For a client's back-channel logout the context's tenant is the client's."
      ],
      endpoint_url: [
        type: {:fun, 2},
        doc:
          "`fn endpoint, ctx -> url | nil end`: the public URL of one of the provider's endpoints, when the app serves them at other paths (rewriting requests to authmk's). Discovery documents advertise it, and DPoP proofs and client assertions are checked against it. `endpoint` is `:oauth2_authorize`, `:oauth2_token`, `:oauth2_userinfo`, `:oauth2_introspect`, `:oauth2_revoke`, `:oauth2_end_session`, `:oauth2_par`, `:oauth2_register`, `:device_code` or `:jwks`. `nil` keeps authmk's URL."
      ],
      tenants: [
        type: :boolean,
        default: false,
        doc:
          "Clients belong to tenants (authmk's `tenant` option; stored as their `reference_id`). A request only finds its own tenant's clients and tokens, a `client_id` is unique per tenant (not across the app), and clients created in a request belong to its tenant. Needs `Authmk.Plugins.JWT` with `tenants: true`, so tenants sign with their own keys. Not with `client_reference`, `client_id_metadata_documents` or `Authmk.Plugins.DeviceAuthorization`. Changes the clients table's indexes: generate a migration."
      ],
      jwt_access_tokens: [
        type: :boolean,
        default: false,
        doc:
          "Make every access token a JWT (RFC 9068), not only those for a `resource`. Without a resource, its `aud` is the client's `client_id`, unless `access_token_claims` sets one. They're stored hashed like the others, so revocation and introspection still work."
      ],
      access_token_claims: [
        type: {:fun, 1},
        doc:
          "`fn %{user: user | nil, client: client, scopes: scopes, resource: resource | nil} -> map end`: extra claims for JWT access tokens (`jwt_access_tokens`, or tokens for a resource), like roles. Protocol claims (`iss`, `sub`, `exp`, `client_id`, `scope`...) can't be replaced; `aud` can, except in tokens for a resource."
      ],
      client_options: [
        type: {:fun, 2},
        doc:
          "`fn client, ctx -> keyword end`: settings for one client (or its tenant) over the provider's: `:code_expires_in`, `:access_token_expires_in`, `:id_token_expires_in`, `:refresh_token_expires_in`, `:require_pushed_authorization_requests`, `:signing_algorithm` (ID, access and logout tokens; the JWT plugin's `algorithm` or one of its `extra_algorithms`), `:client_credentials_subject` (`sub` of client credentials tokens, such as a service account's id; default the `client_id`) and `:default_scopes` (granted in authorization requests without being asked for, among the scopes the client may hold). Called on every grant, so keep it fast."
      ],
      code_expires_in: [type: :pos_integer, default: 60, doc: "Seconds."],
      access_token_expires_in: [type: :pos_integer, default: 3600, doc: "Seconds."],
      id_token_expires_in: [type: :pos_integer, default: 3600, doc: "Seconds."],
      refresh_token_expires_in: [type: :pos_integer, default: 30 * @day, doc: "Seconds."],
      refresh_token_reuse_interval: [
        type: :non_neg_integer,
        default: 10,
        doc:
          "Seconds a rotated refresh token still works, for clients retrying a request whose answer they lost. Later reuse revokes the whole chain."
      ],
      require_pushed_authorization_requests: [
        type: :boolean,
        default: false,
        doc: "Only take authorization requests pushed to `/oauth2/par` first (RFC 9126)."
      ],
      client_id_metadata_documents: [
        type: :boolean,
        default: false,
        doc:
          "Accept clients whose `client_id` is an HTTPS URL to their metadata (Client ID Metadata Documents, as MCP clients use). Fetched on first use and when stale, never from private networks, at most 5 KB. Such clients have no secrets."
      ],
      resolve_host: [
        type: {:fun, 1},
        doc:
          "`fn host -> {:ok, [ip_address]} | :error end`: how metadata document hosts are resolved before fetching (DNS by default). Addresses on private networks are refused either way."
      ],
      allow_dynamic_client_registration: [
        type: :boolean,
        default: false,
        doc: "Serve `POST /oauth2/register` (RFC 7591) to signed-in users."
      ],
      allow_unauthenticated_client_registration: [
        type: :boolean,
        default: false,
        doc:
          "Let anyone register public clients (no secret), as MCP clients expect. Needs `allow_dynamic_client_registration`."
      ],
      client_id_min_length: [
        type: {:in, 1..255},
        default: 8,
        doc:
          "Shortest `client_id` server code may choose (`create_client/3`'s `:client_id`). Generated ones are longer. Lower it to keep short names like `grafana` from another system."
      ],
      trusted_clients: [
        type: {:list, :string},
        default: [],
        doc:
          "`client_id`s of your own apps: they skip consent, and their records are cached for 60 seconds on each node (so disabling one takes up to a minute there)."
      ],
      client_reference: [
        type: {:fun, 1},
        doc:
          "`fn ctx -> reference_id | nil end`: who owns clients created now, like the session's active organization. Clients with the same reference are managed by everyone it returns it for."
      ],
      reference_access: [
        type: {:fun, 3},
        doc:
          "`fn user, reference_id, ctx -> boolean end`: whether a user may sign in to a client owned by that reference, like an organization's members only."
      ],
      client_privileges: [
        type: {:fun, 2},
        doc:
          "`fn action, ctx -> boolean end`, for `:create`, `:read`, `:update`, `:delete` and `:rotate` on the client endpoints. Default: signed-in users manage their own clients."
      ],
      validate_redirect_uri: [
        type: {:fun, 3},
        doc:
          "`fn redirect_uri, registered_uris, default_result -> boolean end`, to replace exact matching."
      ],
      metadata: [
        type: {:fun, 1},
        doc: "`fn document -> document end`, to change what the discovery documents advertise."
      ],
      jwt_bearer_subject: [
        type: {:fun, 3},
        doc:
          "Enables the JWT bearer grant (RFC 7523): `fn sub, client, ctx -> user | nil end` finds the user an assertion speaks for. The client signs the assertion with its own keys, so give this grant only to clients you trust to act for those users."
      ],
      claims: [
        type: {:fun, 1},
        doc:
          "`fn %{user: user, client: client, scopes: scopes, target: :id_token | :userinfo} -> map end`: extra claims for ID tokens and user info; `target` says which. Protocol claims (`sub`, `iss`, `aud`...) can't be replaced."
      ],
      authentication_context: [
        type: {:fun, 2},
        doc:
          "`fn %{user: user, session: session, client: client, acr_values: [String.t()]}, ctx -> %{acr: String.t() | nil, amr: [String.t()] | nil} | nil end`: how the user signed in, for the ID token's `acr` and `amr`, when a code is issued. `acr_values` are what the client asked for; the login page gets them too (`acr_values` in its query), to ask for more when needed. ID tokens from refresh tokens leave them out."
      ]
    )
  end
end
