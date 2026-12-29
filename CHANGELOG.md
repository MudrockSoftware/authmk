# Changelog

authmk follows [Semantic Versioning](https://semver.org). See the
[stability guide](guides/stability.md) for what a version number promises,
and how to upgrade.

## 1.3.1

More for apps running their own OAuth provider. No new tables or columns
unless you turn on `key_states`.

OAuth provider:

- JWT access tokens carry `azp`, the client's `client_id`.
- `claims` callback gets `target`: `:id_token` or `:userinfo`.
- `client_options` takes two more. `client_credentials_subject`: `sub` of
  client credentials tokens. `default_scopes`: granted without being asked
  for, among scopes the client may hold.
- `response_mode=form_post`: answer goes to the client in a posted form,
  through new `GET /oauth2/form-post`. Unknown response modes are refused.
- `login_hint` and `acr_values` reach the sign-in page's query. New
  `authentication_context` option sets `acr` and `amr` in ID tokens.
- `id_token_hint` naming another user asks for a sign-in.
- `POST /oauth2/end-session` works like `GET`.
- `get_client/3`, `list_clients/2`, `update_client/4`,
  `rotate_client_secret/3` and `delete_client/3`: manage clients from
  server code, per tenant.
- `client_id_min_length` option: shorter chosen `client_id`s (default 8).

JWT plugin:

- `list_keys/2` and `rotate_key/2`. Rotate also makes a tenant's first key.
- `key_states: true`: `set_key_state/4` makes a key `active` (signs),
  `passive` (only verifies) or `disabled`. Adds a `state` column: run
  `mix authmk.gen.migration`. Custom key stores need `update/3`.

Social sign-in:

- `account: [social_provider_for: fn name, ctx -> options end]`: providers
  from your database, per tenant. They can't replace a provider in
  `social_providers`, their word on emails isn't taken (`trust_email`), and
  authmk calls them at public addresses only.

Migrations:

- `mix authmk.gen.migration --all-databases`: one migration that runs on
  SQLite, PostgreSQL and MySQL.

## 1.3.0

Options and functions for apps with several tenants, and for bringing users
over from another system. Nothing changes for apps that don't use them,
except endpoint telemetry's new `tenant` metadata key and the fixes near
the end of this list.

- New `endpoint_base_url` option: `fn ctx -> url end`, where authmk's
  endpoints live for a request (say, one path per tenant). Every endpoint
  URL authmk builds uses it: links in emails, social and SSO redirect URIs,
  SAML ACS and metadata URLs, JWKS URL, OAuth provider's endpoints in
  discovery, SCIM locations, error page. Register each tenant's redirect
  URI with the provider. The OAuth provider's issuer does not follow it:
  set `issuer`. `Authmk.Plugins.OAuthProxy` still sends providers to
  production's callback.
- `Authmk.Plugins.Captcha`: `provider`, `secret_key` and `site_key` also
  take a function of the context (`nil` secret: no captcha for that
  request). The token also comes from the provider's form field
  (`cf-turnstile-response`, `g-recaptcha-response`, `h-captcha-response`,
  ...) or `captcha_response`, so plain HTML forms work.
- `Authmk.Plugins.Security`: proof of work also reads `pow_challenge` and
  `pow_nonce` form fields.
- `Authmk.Plugins.MagicLink`: `remember_me` (default `true`) when asking for
  a link, kept for when it is opened.
- `Authmk.Plugins.TwoFactor`: `two_factor_page` and `totp_period` also take
  a function of the context.
- `Authmk.Plugins.Passkey`: `origin`, `rp_id`, `rp_name` and
  `user_verification` also take a function of the context. Rename and
  delete endpoints also take the passkey as `passkey_id`, for HTML forms.
  Without `id` or `passkey_id` they answer 404 `passkey_not_found`, no
  longer 422 `validation_failed`.
- `Authmk.Plugins.EmailOTP`: new `types` option, the code types the plugin
  handles. Endpoints of the others are left out.
- `Authmk.Plugins.AuditLog`: new `tenants` option. Events keep the request's
  tenant in a new `tenant` column (run `mix authmk.gen.migration`). The
  endpoints and `list_events/2` list one tenant's events. `list_events/2`
  with `tenant: :all` lists every tenant's, as the dashboard does.
- `Authmk.Plugins.OAuthProvider`: users list the clients they agreed to
  (`GET /oauth2/get-consents`) and take that back
  (`POST /oauth2/revoke-consent`). Taking it back also ends the client's
  tokens for them. From server code: `list_consents/3` and
  `revoke_consent/4`. A code issued before the revoke gets no tokens after
  it. `create_client/3` takes `:client_secret` to keep a secret from another
  system.
- `Authmk.Plugins.JWT.import_key/3`: signs with a key from another system.
- New `Authmk.Import`: creates users from server code, with a given id and
  password hash (`user/2`). Gives them the authenticator app they already
  use (`totp/3`).
- New `legacy_password_hashers` option and `Authmk.Password.PBKDF2`:
  imported PBKDF2 hashes are checked, then replaced with a
  `password_hasher` hash at the next sign-in. `Authmk.Password` has a new
  optional `handles?/1` callback. The Argon2 and Bcrypt hashers implement
  it. A legacy hasher without it stops the app at startup.
- Endpoint telemetry (`[:authmk, :endpoint, ...]`) and OpenTelemetry spans
  carry the request's `tenant`.
- **Fixed: IPv4 clients of an IPv6 listener shared one rate limit.** A
  listener on `::` (Phoenix's default in production) reports them as
  `::ffff:a.b.c.d`, which authmk grouped into a single /64, so one client
  could use up everyone's sign-in attempts. They are now read as IPv4
  addresses, in sessions, the audit log and IP allow and block lists too.
  Apps that read the client IP from a proxy header weren't affected.
- **Fixed: private IPv4 addresses inside IPv6 ones passed as public.** SSO
  issuers and OAuth client metadata URLs must be on public hosts. NAT64
  (`64:ff9b::/96`) and 6to4 (`2002::/16`) addresses are now checked by the
  IPv4 address inside, so on networks with such a gateway they can't reach
  internal hosts. IPv4-compatible, Teredo and local NAT64 (`64:ff9b:1::/48`)
  addresses are refused.
- Fixed: OAuth provider endpoints crashed on params that aren't text
  (`scope[]=x`, a list as `client_secret`). They now answer with the OAuth
  error. Client credentials with such a `scope` got all the client's scopes,
  now `invalid_scope`.
- Fixed: requests with a body authmk doesn't read (`multipart/form-data`,
  XML, plain text) crashed when no parser ran before authmk. The body now
  counts as empty.
- Fixed: a social provider answering `"access_token": null` crashed the
  callback. The user now gets the error redirect. `GET /account-info` for an
  account without a stored token crashed too, now `unable_to_get_user_info`.
- Fixed: the dashboard's health page never showed when the app's own SAML
  signing certificate expires.
- Deployment guide: new section on running in 256 MB of memory.
- `argon2_elixir` 5.0 and `bcrypt_elixir` 4.0 are allowed next to 4.x and
  3.x. Both drop the `comeonin` dependency. Hash format is the same, so
  stored hashes still verify.

## 1.2.3

Server-rendered pages for what endpoints answer, and two-factor
authentication for apps with several tenants. Nothing changes for apps that
don't use the new functions and options.

- New `Authmk.run/4`: runs an endpoint for a request your app serves
  itself (a controller action behind your own form) and gives you its
  result. Example: `:enable_two_factor`'s authenticator URI and backup
  codes, which a form posting straight to authmk can't show. It goes through
  the same session, hooks, origin check, rate limits and telemetry as a
  request over HTTP. It runs endpoints that change something only for a
  non-`GET` request.
- New `Authmk.Context.put_sign_in_data/3` and `sign_in_data/1`: state an app
  keeps about a sign-in in its hooks. `Authmk.Plugins.TwoFactor` stores it
  with the challenge, so it is there when the second factor finishes the
  sign-in on a later request.
- `Authmk.Plugins.TwoFactor`: `issuer` and `trust_device_days` also take a
  function of the context, for a value per tenant or request.
  `/two-factor/get-totp-uri` uses it too.

## 1.2.2

Security fix for `Authmk.Plugins.OAuthProvider` refresh tokens
([#1](https://github.com/MudrockSoftware/authmk/issues/1)). Upgrade if you
issue refresh tokens (the `offline_access` scope).

- Refresh tokens end with the session they came from. Before, signing out,
  `/revoke-sessions`, a ban or a SCIM deactivation ended that session's
  access tokens but left its refresh tokens working, so a client could keep
  getting new access tokens for the user. This changes behaviour: signing
  out of a session now also ends the `offline_access` refresh tokens it gave
  out, and the client has to send the user through sign-in again.
- A refresh token revoked at `/oauth2/revoke` no longer works for
  `refresh_token_reuse_interval` seconds afterwards.
- When reuse of an old refresh token ended its chain, sending the same token
  again at once was taken for a retry and started the chain again. Revoked
  chains are now deleted, so they stay revoked.
- Banned users (`Authmk.Plugins.Admin`) and users their directory deactivated
  (`Authmk.Plugins.SCIM`) get no tokens from any grant, even from a refresh
  token whose session expired before the ban.
- New optional plugin callback `c:Authmk.Plugin.check_user/2`: refuse new
  credentials for a user who may not sign in any more.
- Back-channel logout also reaches clients that hold only a refresh token
  from the ended session.

One app as the OAuth and OpenID Connect provider of several tenants
(organizations, or realms of your own), and more control over tokens. All
opt-in: nothing changes for apps that don't set the new options.

- New `tenant` option, `fn conn -> tenant_id | nil end`: the tenant a
  request is for. On `Authmk.Context` as `tenant`.
- `Authmk.Plugins.OAuthProvider`, `tenants: true`: clients belong to tenants
  (their `reference_id`). Requests find only their tenant's clients and
  tokens. A `client_id` is unique per tenant. `create_client/3`,
  `public_client/3` and `verify_access_token/3` take `tenant:`.
  `Authmk.Plug.RequireAccessToken` checks the request's tenant. Signed
  sign-in and consent requests (`oauth_query`) only continue in the tenant
  they were made in. Changes the clients table's indexes: run
  `mix authmk.gen.migration` if you turn it on.
- `Authmk.Plugins.JWT`, `tenants: true`: keys per tenant, and `/jwks` lists
  only the request's tenant's. Adds a `tenant` column to the keys table.
  `verify/3` takes `tenant:`.
- `Authmk.Plugins.JWT`, `extra_algorithms`: more algorithms to sign with on
  request, each with its own keys in the JWKS.
- `Authmk.Plugins.OAuthProvider`: `issuer`, `login_page`, `consent_page` and
  `logout_page` may be functions of the context. `endpoint_url` gives the
  public URLs of endpoints the app serves at its own paths (discovery, and
  the URLs DPoP proofs and client assertions are checked against).
- `Authmk.Plugins.OAuthProvider`, `jwt_access_tokens: true`: every access
  token is a JWT (RFC 9068), not only those for a resource. `aud` is the
  client unless `access_token_claims` sets one.
- `Authmk.Plugins.OAuthProvider`, `access_token_claims`: your claims in JWT
  access tokens, like roles.
- `Authmk.Plugins.OAuthProvider`, `client_options`: token and code
  lifetimes, required pushed requests and the signing algorithm per client.
- JWT access tokens carry `auth_time` when a user signed in.

## 1.2.1

- authmk is MIT licensed throughout. The admin dashboard, its analytics and
  `Authmk.Dashboard.Branding` (in `licensed/`) are no longer under the Mudrock
  Source Available License, which is removed. They still need a licence key
  in `AUTHMK_LICENCE_KEY` in production, as before.

## 1.2.0

Authorization across organizations and teams. Run `mix authmk.gen.migration`
after upgrading if you use teams or the new plugin.

- `Authmk.Plugins.Gate`: may this user do this action on this record?
  Declare abilities and roles in code, at four levels: the app
  (`user.role`, from `Authmk.Plugins.Admin`), organization members, teams
  and members inside teams. App admins may do everything. Organization
  admins may do everything in their own organization. Teams pass their
  access to their members, and a member's role in a team narrows it. Each
  organization may override the code's roles and define its own, through
  server functions and endpoints. `allows?/4`, `authorize/4` and
  `abilities/3` read the database on every check.
- `Authmk.Plug.RequireAbility`, and the `:require_ability` hook in
  `Authmk.LiveView`, which checks again on every patch.
- `Authmk.Plugins.Organization`: teams and team members have a nullable
  `role`, set by `Authmk.Plugins.Gate`.
- `Authmk.Plugins.AuditLog` records changes to teams, team members and
  organizations' roles.
- Plugins may check their options against the other plugins at startup
  with the optional `c:Authmk.Plugin.check_plugins/2` callback.

## 1.1.0

The admin dashboard grows from a browser into a place to run your app's
auth. Every page shows only what the app has set up. Every change made
from the dashboard goes to the audit log (`dashboard.*` events, with the
admin as the actor). Run `mix authmk.gen.migration` after upgrading if you
add `Authmk.Dashboard.Branding` or new fields.

### Dashboard (needs a licence key in production)

- **Analytics**: active users, sign-ins and sign-ups per day and by method,
  failed sign-ins and why, email verification and second-factor adoption,
  for a date range (up to a year) and an organization's members. CSV
  exports of users, audit events and the daily figures, with spreadsheet
  formulas neutralised, capped at 50,000 rows and audited.
- **Users**: create, edit (name, email, picture and the fields your schema
  declares, by their types, where `input: true` allows), verify emails, set
  passwords and roles, ban with a reason and duration, revoke sessions,
  unlink accounts (never the last one), impersonate and delete. A new email
  set by an admin isn't verified until someone verifies it. Changes run
  through `Authmk.Plugins.Admin`'s endpoints, so its rules hold.
- **What a user can see and do**: their roles and permissions in the app and
  in each organization (built-in or the organization's own) and team,
  where each comes from, and their sessions, linked accounts, API keys and
  second factors.
- **Organizations**: create, edit, delete, members and their roles, teams
  and invitations, as an app admin who isn't a member.
- **Payments**: recurring revenue from the plans' prices, by plan and
  provider and per currency; new and cancelled subscriptions; subscriptions
  per user and organization; changing plans, cancelling and resuming
  through the provider.
- **Integrations**: health checks of email and SMS senders, social and SSO
  providers (discovery, client credentials, certificate and client-secret
  expiry), SCIM connections, payment webhooks, secondary storage, background
  jobs and the audit log, with warnings on the home page.
- **Branding**: `Authmk.Dashboard.Branding`, a plugin that keeps the app's
  name, logo and colour. Edit them in the dashboard. The dashboard, authmk's
  pages and `Authmk.Emails` use them. Your app serves the logo at
  `<base URL>/branding/logo`, so that nothing in it runs. Without a licence
  key outside development, pages and emails keep authmk's look.
- New Admin permissions for the dashboard: `organization: create, update,
  delete`, `subscription: update` and `branding: update`, granted to the
  default `admin` role. Custom access control that includes
  `Authmk.Plugins.Admin.Permissions.statements()` gets them too.

### Library

- **Branding hook**: plugins may implement the new optional
  `c:Authmk.Plugin.branding/1` (app name, logo URL, primary colour).
  `Authmk.Branding.get/1` merges it over the config, drops invalid values
  and works out a readable text colour. The error page and `Authmk.Emails`
  use it. A branding plugin that fails falls back to the defaults.
- **Your own error page**: `errors: [page: {module, function}]` renders the
  app's template at `/auth/error`, with the error and the branding. If it
  raises, authmk's page is shown instead.
- **Payments**: plans take optional prices (`amount`, `annual_amount`,
  `currency`, in minor units, checked at startup).
  `Authmk.Payments.change_plan/4`, `cancel/3` and `resume/2` manage
  subscriptions from server code through the provider (Stripe, Polar,
  Chargebee, Creem, Dodo Payments and Commet). Changes are saved as webhooks
  save them, so lifecycle hooks fire. New: `monthly_amount/2`, `active?/1`,
  `provider/1`, `supports?/2`, and the optional `change_plan/4` and
  `resume/3` callbacks of `Authmk.Payments.Provider`. New error codes:
  `subscription_canceled`, `not_scheduled_to_cancel`, `not_supported` and
  `plan_change_needs_payment`.
- **Organizations from server code**: `Authmk.Plugins.Organization` gains
  `create_organization/3`, `update_organization/3`, `delete_organization/2`,
  `invite_member/6`, `cancel_invitation/2`, and with teams `create_team/3`,
  `update_team/3`, `remove_team/2`, `add_team_member/3` and
  `remove_team_member/3`. They make the endpoints' checks, minus the
  caller's own permissions, and run the hooks. Invalid ids now give
  not-found errors instead of raising, in `add_member/4`,
  `set_member_role/4` and `remove_member/3` too.
- **Audit log**: sign-ins and sign-ups record how (`metadata.method`:
  `"email"`, a provider's id, `"passkey"`, `"sso"`, `"two-factor"`...).
  Failed sign-ins are recorded as `sign_in.failed`, with the method and the
  error code, never the email tried.
- `Authmk.Plugins.LastSignInMethod` now also records Apple's form-post
  social callbacks.

## 1.0.0

First stable release. The [stability guide](guides/stability.md) covers its
public API, plugin API, endpoints and error codes from here on.

Everything planned for 1.0: email and password, sessions, social sign-in
with more than 40 built-in providers, two-factor authentication, passkeys,
magic links and one-time codes, organizations and access control, admin,
API keys and service accounts, an OAuth 2.1 and OpenID Connect provider with
MCP authorization, SAML and OIDC single sign-on, SCIM provisioning, audit
logs, the Security plugin, payments, and SQLite, PostgreSQL, MySQL and
MariaDB support.

### Security

Found while documenting 1.0, and fixed before release:

- **Admin roles had no ceiling.** A custom admin role with a few actions,
  like `user: [:set_password]`, could use them on stronger accounts, admins
  included. `user: [:set_role]` could hand out any role, its own
  included. An admin now needs every admin permission a user has to change
  them, sign in as them or give them a role (`Admin.can_manage?/3`). The
  dashboard checks the same.
- **Organization roles had no ceiling either.** With custom roles, someone
  allowed to invite or update members could invite or promote people to a
  stronger role than their own. They now need every management permission
  the role grants.
- **SSO providers could create verified accounts for any email.** Anyone may
  register a provider, and new users took its `email_verified` claim.
  Social sign-in then linked those accounts. Only a provider's verified
  domain makes an email verified now.
- **SCIM `link_existing_users` reached past the organization.** With
  organizations, a connection now only links users who are already members
  of its organization. A provider tied to an organization only accepts that
  organization's connections, and an email changed through SCIM becomes
  unverified.
- **Pairwise OAuth clients could learn users' ids** from JWT access tokens
  and introspection. Both now give the client its pairwise subject.
- **Client IPs could be spoofed** behind proxies that append to
  `x-forwarded-for`: authmk read the leftmost address, which the client
  controls. It now reads from the right, skipping private addresses.
- **`change-email` revealed which emails have accounts.** It answers the same
  for taken addresses now, without changing or sending anything; so does
  `email-otp/request-email-change`.
- **Old change-email links kept working** after a later change, so a link
  sent to a mistyped address could still move the account there. Links and
  codes now only work from the address they were issued for.
- **Password resets by code left other sessions signed in.** Resets by
  email code or SMS code now end them, like resets by link, and run
  `on_password_reset`.
- **A failed OAuth token request could log tokens** from a response in an
  unexpected shape. Only the status and OAuth error fields are logged.
- **SSRF guards are checked when connecting.** Requests to URLs someone
  else chose resolve the host, refuse it unless every address is public,
  and connect to the address that was checked, so DNS rebinding can't
  reach a private network (`Authmk.OAuth.HTTP.public_hosts_only/1`). This
  covers client metadata documents and SSO providers registered at
  runtime, now including the token, user info and JWKS endpoints their
  discovery documents list, which weren't checked before and must be
  HTTPS. It also covers OAuth clients' `jwks_uri` and
  `backchannel_logout_uri`, except for `trusted_clients`.
- **Passkey and SIWE sign-ups no longer hold unproven emails.** The account
  gets a placeholder email, and the address it was given gets a change-email
  link. The address joins the account, verified, when the link is opened.
  Before, anyone could take an address this way, keep its owner from
  signing up, and wait in the account the owner would reach with a magic
  link or a password reset. Both endpoints take an optional `callback_url`
  for that link.
- **Unverified emails change through a link too.** `POST /change-email`
  used to move an unverified account to the new address at once. Now the
  new address gets the link, as for verified ones, so no account holds an
  address nobody proved.
- **SIWE nonces can't be cancelled by others.** Asking for a nonce used to
  replace the wallet's pending one, so anyone could keep a wallet's sign-in
  failing. Each nonce now stands alone, and still works once.
- **Phone codes are limited per number.** `send_limit` (5 an hour by
  default) caps codes to one number from any client, against SMS pumping.
  Reset requests count before the number is looked up.
- **Bcrypt refuses new passwords over 72 bytes** with `password_too_long`,
  instead of ignoring the rest. Passwords set before keep working.
- **Device authorization**: with the OAuth provider, only its registered
  clients with the device code grant get codes, for scopes they may ask
  for. The scope is checked again before an approved code is used up.

### Added

- Google One Tap `require_nonce: true` and `POST /one-tap/nonce`: a
  credential only works with an unused nonce from authmk, so a leaked one
  can't be replayed.
- EmailPassword `reset_password_page`: where reset links go when they were
  requested without `redirect_to`. Without either, the link ends on the
  error page (it used to answer with a JSON error) and a warning is logged.
- The optional `c:Authmk.Password.max_bytes/0` callback, and
  `Authmk.PasswordPolicy.check/4`.
- SCIM: a user deactivated by `DELETE` (`on_delete: :deactivate`) can be
  provisioned again by the same connection, with their account and SCIM id.

### Changed

- `revoke_sessions_on_password_reset` defaults to `true`: a reset ends every
  session, since whoever knew the old password may still be signed in.
- The Security plugin's `unique_canonical` docs said it was on by default.
  It is off, as before.
- Migration, schema-resolution and OAuth-flow internals are no longer
  documented. They were never meant to be called.
- Every log message goes through `Authmk.Log`, so `domain: [:authmk]`
  filters catch the billing, SSO, Stripe, Dub, Autumn, last sign-in method
  and dashboard messages too.

### Fixed

- `LastSignInMethod` records Google One Tap's redirect mode.
- The dashboard's lists failed on MySQL.
