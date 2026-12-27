# Deployment

## Secrets

authmk reads `AUTHMK_SECRET` at startup. It refuses to start without one, or
with one shorter than 32 characters. Generate it:

```sh
mix authmk.gen.secret
```

To rotate it without signing everyone out, switch to versioned secrets in
`AUTHMK_SECRETS`, newest first:

```sh
AUTHMK_SECRETS="2:new-secret,1:old-secret"
```

New cookies and tokens use version 2. Ones made with version 1 keep working
until you remove it. Changing `AUTHMK_SECRET` without this signs everyone out.

## Base URL

Set `AUTHMK_BASE_URL` (the installer reads it in `config/runtime.exs`) to your
public URL, like `https://example.com`. authmk builds email links from it and
trusts it as an origin. For several domains or preview deployments, use an
allow list instead (see `Authmk.BaseURL`).

To serve authmk under a different path per tenant (like
`/orgs/acme/auth`), set `endpoint_base_url: &MyApp.Auth.endpoint_base_url/1`,
a function of the context that returns that URL. Every endpoint URL authmk
builds then starts there:

- Links in emails (verification, password reset, magic links).
- Social and SSO redirect URIs, SAML ACS and metadata URLs. Register each
  tenant's redirect URI with the provider.
- The JWKS URL and the OAuth provider's endpoints in discovery. The
  provider's issuer does not follow: set its `issuer` option.
- SCIM locations and the error page.

## Migrations in releases

authmk's migrations are normal Ecto migrations in `priv/repo/migrations`, so
the usual release migrator runs them:

```elixir
defmodule MyApp.Release do
  @app :my_app

  def migrate do
    Application.load(@app)

    for repo <- Application.fetch_env!(@app, :ecto_repos) do
      {:ok, _, _} = Ecto.Migrator.with_repo(repo, &Ecto.Migrator.run(&1, :up, all: true))
    end
  end
end
```

Add `mix authmk.gen.migration --check` to CI, so a schema change can't ship
without its migration. With `advanced: [validate_schema: true]` the auth
module also checks the database at boot.

## Behind a proxy

Behind a load balancer, the connection's IP is the proxy's. Tell authmk which
header holds the client IP, so rate limits apply per client:

```elixir
config :my_app, MyApp.Auth, advanced: [ip_address_headers: ["x-forwarded-for"]]
```

Only do this behind a proxy that sets the header. Otherwise clients can set
it and dodge rate limits. Proxies append to `x-forwarded-for`, so authmk reads
it from the right: the first public address it finds is the client's, and
private addresses (your own proxies) are skipped. If your clients reach you
over a private network, use a header your proxy overwrites instead, such as
`x-real-ip`.

## Small machines

A Phoenix app with authmk runs on one CPU and 256 MB of memory, when its
release loads code as needed. Two things take the memory:

- **Loaded code.** A release loads every module of every dependency when it
  starts. A new Phoenix app without authmk idles at about 155 MB that way;
  authmk with every plugin adds about 20 MB.
- **Password hashing.** Argon2id uses 64 MB while it hashes a password: at
  sign-in, sign-up and password changes, and for sign-ins with an unknown
  email too. Hashes run on the VM's dirty CPU schedulers, one per core, so
  one core hashes one password at a time and other requests wait their
  turn. The peak is 64 MB per core, however many people sign in at once.

Together that leaves a default release too little room. Make the release
load each module on first use, in `rel/env.sh.eex`
(`mix release.init` creates it):

```sh
export RELEASE_MODE=interactive
```

The first request that needs a module waits for it to load. Nothing else
changes.

Measured with `examples/phoenix_app` (every plugin, SQLite) in a container
limited to one CPU and 256 MB, with each sign-in from its own IP address:

| Release | Idle | 200 sign-ins at once | 600 sign-ins at once |
|---|---|---|---|
| Default | 177 MB | Killed: out of memory | |
| `RELEASE_MODE=interactive` | 85 MB | 188 MB at the peak | 229 MB at the peak |

Memory holds; time is what a burst costs. One core answered about eleven
sign-ins a second in this test, so the 600 waited up to a minute.

On a machine this size, also check:

- **Cores.** With no CPU limit, a container sees every core of its host, and
  each core can hash a password at the same time: four cores take 256 MB
  for hashing alone. Allow one hash at a time with `+SDcpu 1` in
  `rel/vm.args.eex`.
- **Argon2's cost.** Keep the defaults. A lower `m_cost` saves memory by
  making stolen hashes cheaper to crack.
- **Remote shells.** `bin/my_app remote` and `bin/my_app rpc` start a second
  VM on the same machine, which needs memory of its own.
- **SQLite.** `ecto_sqlite3` lets each connection of the pool cache up to
  64 MB of the database (`cache_size: -64000`, in kilobytes). The caches
  grow with the database, so set `cache_size` and `pool_size` to what the
  machine has left.

## Several nodes

Rate limits live in memory by default, so each node counts separately.
To share them, and to keep sessions out of the database, use Redis or Valkey:

```elixir
children = [{Redix, {System.fetch_env!("REDIS_URL"), [name: MyApp.Redix]}}, MyApp.Repo, MyApp.Auth, ...]

config :my_app, MyApp.Auth,
  secondary_storage: {Authmk.Storage.Redis, conn: MyApp.Redix},
  rate_limit: [storage: :secondary_storage]
```

Or keep rate limits in the database with `Authmk.Plugins.DatabaseRateLimit`.

## Logs

authmk's log messages carry `domain: [:authmk]`, so standard Logger filters
can silence or route them. See `Authmk.Log`.
