# OAuth provider

Other apps sign their users in with your accounts ("Sign in with Acme")
and get tokens for your APIs. `Authmk.Plugins.OAuthProvider` makes your app
an OAuth 2.1 authorization server and OpenID Connect provider. Runs the
authorization code flow with PKCE. Other grants: refresh token, client
credentials, device code and JWT bearer.

## Setup

Provider needs `Authmk.Plugins.JWT`: its keys sign ID tokens. Most OpenID
Connect clients expect RS256. JWT plugin default is EdDSA, so set it:

```elixir
use Authmk,
  plugins: [
    Authmk.Plugins.EmailPassword,
    {Authmk.Plugins.JWT, algorithm: "RS256"},
    {Authmk.Plugins.OAuthProvider,
     login_page: "/sign-in",
     consent_page: "/consent",
     scopes: ["openid", "profile", "email", "offline_access", "read"]}
  ],
  ...
```

Then run `mix authmk.gen.migration` and `mix ecto.migrate`. `login_page`
and `consent_page` are your pages. `scopes` lists every scope clients may
ask for (default: `openid`, `profile`, `email` and `offline_access`).

## Registering clients

Register your own apps from server code, for example in a seed or mix
task. Metadata uses RFC 7591 names:

```elixir
{:ok, client} =
  Authmk.Plugins.OAuthProvider.create_client(MyApp.Auth, %{
    "client_name" => "Acme CRM",
    "redirect_uris" => ["https://crm.example.com/callback"],
    "grant_types" => ["authorization_code", "refresh_token"],
    "scope" => "openid profile email offline_access"
  })

client.client_id
client.client_secret # shown only now; stored hashed
```

Options: `user_id:` and `reference_id:` (an organization) own the client;
`skip_consent: true` is for your own first-party apps (or list their ids in
`trusted_clients`).

Checked on every registration:

  * Redirect URIs are HTTPS, or HTTP on `localhost` and loopback addresses.
    Native apps (`"application_type" => "native"`) may also use their own
    schemes, like `com.example.app:/callback`. Fragments and `javascript:`,
    `data:`, `vbscript:` and `file:` URIs are refused.
  * `token_endpoint_auth_method` is `client_secret_basic` (default),
    `client_secret_post`, `private_key_jwt` or `none` (public client, no
    secret).
  * Public clients can't use `client_credentials` or the JWT bearer grant.
  * `scope` may only name the provider's `scopes`.
  * Every client needs PKCE. A confidential client may opt out with
    `"require_pkce" => false`.

Signed-in users manage their own clients through
`POST /auth/oauth2/create-client`, `GET /auth/oauth2/get-client`,
`GET /auth/oauth2/get-clients`, `POST /auth/oauth2/update-client`,
`POST /auth/oauth2/delete-client` and `POST /auth/oauth2/client/rotate-secret`.
`client_privileges` decides who may do what. `client_reference` lets an
organization's members share clients.

### Dynamic registration

With `allow_dynamic_client_registration: true`, clients register themselves
at `POST /auth/oauth2/register` (RFC 7591):

```http
POST /auth/oauth2/register
{"client_name": "MCP Inspector", "redirect_uris": ["http://localhost:6274/oauth/callback"]}

201 {"client_id": "...", "client_name": "MCP Inspector", "token_endpoint_auth_method": "none", ...}
```

By default this needs a signed-in user, who then owns the client. With
`allow_unauthenticated_client_registration: true`, anyone may register
public clients, and only those. Any origin may call it (10 a minute). The
session only counts from trusted origins, so another site can't register
clients in a signed-in user's name.

### Client ID metadata documents

With `client_id_metadata_documents: true`, a client's `client_id` may be an
HTTPS URL that serves its metadata as JSON, as MCP clients do. No
registration step: authmk fetches the document when the client shows up,
and again when it goes stale (after its `max-age`, between 5 minutes and a
day). The fetch is guarded: HTTPS only, no redirects, at most 5 KB and 5
seconds, and never to private, loopback or link-local addresses. That's
checked again when connecting, against the address the connection uses,
so DNS rebinding can't get around it. The document's `client_id` must
equal its URL. It can't hold a secret, so these clients are public or use
`private_key_jwt`. A document that can't be fetched again isn't trusted.

## Signing in

Client sends the user to the authorization endpoint:

```
GET /auth/oauth2/authorize?response_type=code&client_id=...
    &redirect_uri=https://crm.example.com/callback&scope=openid%20email
    &state=...&nonce=...&code_challenge=...&code_challenge_method=S256
```

  1. If the user isn't signed in, they go to your `login_page` with
     `client_id`, `scope` and `oauth_query`. After sign-in, your page
     posts `oauth_query` to `POST /auth/oauth2/continue` and follows the
     `url` it gets back.
  2. If they haven't agreed to these scopes for this client, they go to
     your `consent_page` with the same parameters. Show what the client
     is (`GET /auth/oauth2/public-client?client_id=...` gives its name,
     logo and links), then post the answer:

     ```http
     POST /auth/oauth2/consent
     {"oauth_query": "...", "accept": true}

     200 {"redirect": true, "url": "https://crm.example.com/callback?code=...&state=...&iss=..."}
     ```

     `scope` may narrow what was asked. `accept: false` sends the client
     `access_denied`.
  3. Client trades the code for tokens:

     ```http
     POST /auth/oauth2/token
     Authorization: Basic <client_id:client_secret>

     grant_type=authorization_code&code=...&redirect_uri=...&code_verifier=...

     200 {"access_token": "...", "token_type": "Bearer", "expires_in": 3600,
          "scope": "openid email offline_access", "refresh_token": "...", "id_token": "eyJ..."}
     ```

Refresh token comes only with the `offline_access` scope, and only for
clients registered with the `refresh_token` grant. ID token comes only
with `openid`.

`prompt=none`, `prompt=login`, `prompt=consent` and `max_age` work as
OpenID Connect describes. `prompt=login` and `max_age` need a sign-in made
after the request, not before.

### What's verified

  * Until the redirect URI is known to be registered for the client, errors
    go to authmk's error page, never to the URI.
  * Redirect URIs match exactly. Native apps may use any port on a
    loopback URI (RFC 8252). `validate_redirect_uri` can replace the rule.
  * Only `S256` PKCE is accepted. A code issued with a challenge needs its
    verifier, and one issued without can't be redeemed with one.
  * `oauth_query` is signed and expires after 10 minutes, so the request
    can't change between your pages.
  * A code works once, for its client and redirect URI, for 60 seconds
    (`code_expires_in`), and only while the session it came from is alive.
  * Codes, access tokens, refresh tokens and client secrets are stored
    hashed.
  * Refresh tokens rotate on every use. A used token still works for
    `refresh_token_reuse_interval` seconds (10), for a client retrying a
    lost answer. After that, using it again revokes the whole chain. A
    revoked chain stays revoked: the retry window doesn't apply to it.
  * Refresh tokens belong to the session they came from, through every
    rotation. When that session ends (sign-out, `/revoke-sessions`, a ban,
    a directory deactivating the user), its refresh tokens end with it,
    `offline_access` or not. A session that expires leaves them.
  * Every grant asks the plugins whether the user may still get tokens
    (`c:Authmk.Plugin.check_user/2`). Banned users (`Authmk.Plugins.Admin`)
    and users their directory deactivated (`Authmk.Plugins.SCIM`) get
    `invalid_grant`, even from a refresh token whose session expired long
    ago.

`POST /auth/oauth2/par` takes pushed authorization requests (RFC 9126);
`require_pushed_authorization_requests: true` makes them mandatory. Clients
with `"dpop_bound_access_tokens" => true` must use DPoP (RFC 9449).

## The other endpoints

  * `GET` or `POST /auth/oauth2/userinfo` answers with the user's claims
    for an access token with the `openid` scope: `sub`, `name`, `picture`
    and `updated_at` with `profile`, `email` and `email_verified` with
    `email`, plus your own from the `claims` option. Your claims can't
    replace protocol ones like `sub` or `iss`.
  * `POST /auth/oauth2/introspect` (RFC 7662) tells a confidential client
    whether a token is active, with its `scope`, `client_id`, `sub` and
    `exp`. Inactive and unknown tokens get `{"active": false}`.
  * `POST /auth/oauth2/revoke` (RFC 7009) revokes a token, only for the
    client it was issued to. Revoking a refresh token revokes its chain and
    the access tokens it gave out. Unknown tokens get the same `200`.
  * `GET` or `POST /auth/oauth2/end-session` signs users out (OpenID Connect
    RP-Initiated Logout). With an `id_token_hint` from the current session
    they're signed out at once; otherwise they confirm on your
    `logout_page`. When a session ends, clients with a
    `backchannel_logout_uri` are told with a signed logout token. The
    access and refresh tokens that session gave out end with it.

  * `GET /auth/oauth2/get-consents` lists the clients the signed-in user
    agreed to, with their scopes. `POST /auth/oauth2/revoke-consent`
    (`client_id`) takes that back: the client must ask again, and every
    token it holds for the user ends. From server code (an admin console),
    `list_consents/3` and `revoke_consent/4`.

Anyone who can register a client chooses its `jwks_uri` and
`backchannel_logout_uri`, so authmk only sends requests there over HTTPS,
to public addresses (checked when connecting). Your own apps listed in
`trusted_clients` may use addresses on your private network.

Token, introspection and revocation endpoints authenticate the client with
its registered method: HTTP Basic, `client_secret` in the body, a
`private_key_jwt` assertion, or for public clients only `client_id`.

## Discovery

authmk serves `/auth/.well-known/openid-configuration` and
`/auth/.well-known/oauth-authorization-server`. Clients look for them at
your app's root, so add `Authmk.Plug.WellKnown` early in your endpoint or
router:

```elixir
plug Authmk.Plug.WellKnown, auth: MyApp.Auth
```

Serves both at the root, also with the issuer's path after them
(`/.well-known/oauth-authorization-server/auth`), to any origin. Other
requests pass through. Signing keys are at `/auth/jwks` (`jwks_uri`).
`metadata` option changes what the documents advertise.

## Protecting your API

Check access tokens with `Authmk.Plug.RequireAccessToken`:

```elixir
pipeline :api do
  plug Authmk.Plug.RequireAccessToken, auth: MyApp.Auth, scopes: ["read"]
end
```

With a valid token, the conn gets `:access_token`, `:current_user` (`nil`
for client credentials tokens) and `:current_principal`. Without one it
halts with a 401, or a 403 for a missing scope, with a `WWW-Authenticate`
header that says why. DPoP-bound tokens must come as
`Authorization: DPoP <token>` with a proof for that request.

Elsewhere, call `Authmk.Plugins.OAuthProvider.verify_access_token/3`.

### Tokens for other services

List your APIs in `resources`. A client then asks for a token for one with
the `resource` parameter (RFC 8707). It gets a JWT (RFC 9068) with the
resource as its `aud`, signed with the JWT plugin's keys. The API can check
it alone with the JWKS. A resource outside `resources` is refused with
`invalid_target`. A code or refresh token can't be traded for another
resource than the one approved.

## MCP servers

MCP clients find this server, register and get tokens on their own:

```elixir
{Authmk.Plugins.OAuthProvider,
 login_page: "/sign-in",
 consent_page: "/consent",
 resources: ["https://example.com/mcp"],
 allow_dynamic_client_registration: true,
 allow_unauthenticated_client_registration: true}
```

Publish the MCP server's metadata (RFC 9728), and protect its route:

```elixir
plug Authmk.Plug.WellKnown,
  auth: MyApp.Auth,
  protected_resources: [
    [resource: "https://example.com/mcp", scopes: ["openid"], name: "My MCP server"]
  ]

plug Authmk.Plug.RequireAccessToken,
  auth: MyApp.Auth,
  resource: "https://example.com/mcp",
  resource_metadata: "https://example.com/.well-known/oauth-protected-resource/mcp"
```

Client without a token gets a 401 whose `WWW-Authenticate` header points
at the metadata. From there it finds this server, registers itself, and
asks for a token with `resource` set to the MCP server's URL. Registration,
token and user info allow CORS, so this works from a browser too. Each
protected resource must be one of the provider's `resources`.

## Access tokens as JWTs

With `jwt_access_tokens: true`, every access token is a JWT (RFC 9068)
that APIs can check alone with the JWKS, not only tokens for a resource.
Without a resource its `aud` is the client's `client_id`. Add your own
claims, like roles, with `access_token_claims`:

```elixir
{Authmk.Plugins.OAuthProvider,
 jwt_access_tokens: true,
 access_token_claims: fn %{user: user, client: client, scopes: _scopes, resource: _resource} ->
   %{"roles" => MyApp.Roles.for(user, client), "aud" => ["account", client.client_id]}
 end,
 ...}
```

`user` is `nil` for client credentials tokens. Protocol claims (`iss`,
`sub`, `exp`, `client_id`, `scope`...) can't be replaced; `aud` can, except
in tokens for a resource. Tokens are still stored hashed, so revocation
and introspection work as for the others.

## Settings per client

`client_options` returns settings for one client, over the provider's:

```elixir
client_options: fn client, _ctx ->
  if client.client_id == "legacy-app",
    do: [signing_algorithm: "RS256", access_token_expires_in: 300],
    else: []
end
```

May set `:code_expires_in`, `:access_token_expires_in`,
`:id_token_expires_in`, `:refresh_token_expires_in`,
`:require_pushed_authorization_requests` and `:signing_algorithm`. A
signing algorithm must be the JWT plugin's `algorithm` or one of its
`extra_algorithms`, which get their own keys in the JWKS:

```elixir
{Authmk.Plugins.JWT, algorithm: "EdDSA", extra_algorithms: ["RS256"]}
```

Two more: `:client_credentials_subject`, the `sub` of client credentials
tokens (a service account's id, say; default the `client_id`), and
`:default_scopes`, granted without being asked for, among the scopes the
client may hold.

## Managing clients from server code

`get_client/3`, `list_clients/2`, `update_client/4`,
`rotate_client_secret/3` and `delete_client/3` need no session. With
tenants, pass `tenant:`.

```elixir
{:ok, client} =
  OAuthProvider.update_client(MyApp.Auth, "reports-service", %{"client_name" => "Reports"},
    disabled: true
  )

{:ok, secret} = OAuthProvider.rotate_client_secret(MyApp.Auth, "reports-service")
```

The old secret stops working at once. Chosen `client_id`s need 8
characters; `client_id_min_length` changes that.

## How the user signed in

Clients ask for a level of sign-in with `acr_values`. The sign-in page gets
it in its query, with `login_hint`. `authentication_context` says what
happened, for the ID token's `acr` and `amr`:

```elixir
authentication_context: fn %{session: session, acr_values: _asked}, _ctx ->
  if MyApp.Auth.two_factor?(session),
    do: %{acr: "gold", amr: ["pwd", "otp"]},
    else: %{acr: "silver", amr: ["pwd"]}
end
```

authmk doesn't enforce `acr_values`: ask for more on your sign-in page.

## Signing keys

`Authmk.Plugins.JWT.rotate_key/2` makes a new key that signs from now on;
older ones still verify. With the JWT plugin's `key_states: true`,
`set_key_state/4` retires a key: `"passive"` stops it signing, then
`"disabled"` takes it out of the JWKS once its last tokens expired.

## Tenants

One app can be the provider for several tenants, such as organizations or
your own realms. Each has its own clients, issuer, endpoints and signing
keys. authmk's `tenant` option says which tenant a request is for. The app
picks it from the path or host before forwarding to authmk:

```elixir
use Authmk,
  tenant: &MyApp.Auth.tenant/1,
  plugins: [
    Authmk.Plugins.EmailPassword,
    {Authmk.Plugins.JWT, algorithm: "RS256", tenants: true},
    {Authmk.Plugins.OAuthProvider,
     tenants: true,
     issuer: &MyApp.Auth.issuer/1,
     endpoint_url: &MyApp.Auth.endpoint_url/2,
     login_page: &MyApp.Auth.login_page/1,
     consent_page: &MyApp.Auth.consent_page/1}
  ],
  ...

def tenant(conn), do: conn.private[:realm]
def issuer(ctx), do: "https://id.example.com/realms/" <> ctx.tenant
def endpoint_url(:oauth2_token, ctx), do: issuer(ctx) <> "/token"
def endpoint_url(_endpoint, _ctx), do: nil
```

A plug of yours matches `/realms/:realm/...`, puts the realm on the conn
and rewrites the path to authmk's (`/oauth2/token`, `/jwks`,
`/.well-known/openid-configuration`...) before calling the auth module.
`endpoint_url` returns those public URLs (`nil` keeps authmk's). Discovery
then advertises them, and DPoP proofs and client assertions are checked
against them.

With `tenants: true`:

  * Clients belong to a tenant: their `reference_id`. Create them with
    `create_client(MyApp.Auth, metadata, tenant: "acme")`; clients created
    through the endpoints belong to the request's tenant. A `client_id` is
    unique per tenant, so two tenants may each have their own `grafana`.
    Run `mix authmk.gen.migration`: the clients table's unique index changes.
  * A request finds only its tenant's clients, access tokens and refresh
    tokens. Introspection, revocation, user info and `verify_access_token/3`
    (`tenant:`) treat other tenants' tokens as unknown.
  * The sign-in and consent pages must post `oauth_query` back within the
    tenant (to `/oauth2/continue` and `/oauth2/consent` with the tenant
    set): a request only continues in the tenant it was made in.
  * The JWT plugin's `tenants: true` keeps signing keys per tenant (a
    `tenant` column on its table), and `/jwks` serves only the request's
    tenant's keys. Tokens for a client, and its back-channel logout tokens,
    are signed by the client's tenant, with its issuer.
  * Users are not per tenant: one account may use clients of several
    tenants. Limit who may sign in to a tenant's clients with
    `reference_access`.

  * Consents are listed and revoked within the request's tenant.

`client_reference`, `client_id_metadata_documents` and
`Authmk.Plugins.DeviceAuthorization` aren't supported with tenants yet.

### Moving from another provider

Clients keep their ids and secrets: `create_client(MyApp.Auth, metadata,
client_id: "grafana", client_secret: old_secret)`. Signing keys come over
with `Authmk.Plugins.JWT.import_key(MyApp.Auth, private_jwk_or_pem,
algorithm: "RS256", tenant: "acme")`; the key signs from then on, under a
new `kid`. Users come over with `Authmk.Import` (see
[Email, password and sessions](email-password-and-sessions.md#importing-users)).

## Devices and CLIs

Add `Authmk.Plugins.DeviceAuthorization` for the device code grant (RFC
8628). The device asks for codes, the user approves on your
`verification_uri` page, and the device polls the provider's token
endpoint:

```elixir
{Authmk.Plugins.DeviceAuthorization, verification_uri: "https://example.com/device"}
```

```http
POST /auth/device/code
{"client_id": "...", "scope": "openid"}

200 {"device_code": "...", "user_code": "BCDF-GHJK", "verification_uri": "https://example.com/device", ...}
```

Your page looks the code up with `GET /auth/device?user_code=...`, shows
which client asks, and posts `user_code` to `POST /auth/device/approve` or
`POST /auth/device/deny`. The device polls `POST /auth/oauth2/token` with
`grant_type=urn:ietf:params:oauth:grant-type:device_code`, its
`device_code` and `client_id` (and `resource`, for an MCP server). It gets
`authorization_pending` or `slow_down` until the user decides. Device codes
are stored hashed and work once.

Only registered, enabled clients with that grant type get codes, for
scopes they may ask for. Others get `invalid_client`,
`unauthorized_client` or `invalid_scope`, so a code never names a client
that doesn't exist. The scope is checked again before an approved code is
used up. Pass DeviceAuthorization's `validate_client` to decide yourself
instead.
