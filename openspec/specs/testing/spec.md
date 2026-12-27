# testing Specification

## Purpose

How authmk is tested: emulation tests in the library, both example apps as a second test ground, fuzz tests for parsers of untrusted input.

## Requirements

### Requirement: Tests ship with the change

Every feature and every bug fix MUST ship with tests. A feature is done only when tested in the library and exercised in both example apps.

#### Scenario: Bug fixed

- **WHEN** a bug is fixed
- **THEN** a regression test covers it, with a comment above linking the issue

### Requirement: One SQLite database per test

Each library test SHALL create a uniquely named SQLite file in a temp directory, run authmk's generated migrations against it, and delete it afterwards. Tests never share a database, so all run with `async: true`. The Ecto SQL sandbox SHALL NOT be used for library tests.

#### Scenario: Two tests run at once

- **WHEN** two tests run concurrently
- **THEN** each has its own database file

### Requirement: Configure like a user

A test SHALL define an auth module with `use Authmk`, its plugins and options, backed by that test's repo.

#### Scenario: Plugin option tested

- **WHEN** a test covers a plugin option
- **THEN** the option is set on a test auth module, as an app would set it

### Requirement: Public entry points only

Tests SHALL go through HTTP requests against the auth router (`Plug.Test`) and the documented public API. They check what a user could observe: status codes, bodies, cookies, database rows, emails and SMS sent, telemetry events.

#### Scenario: Endpoint behavior tested

- **WHEN** a test covers an endpoint
- **THEN** it sends a request to the router and asserts on the response

### Requirement: Full flows

Tests SHALL cover full flows, not single functions. Example: sign up, receive the verification email, verify, sign in, refresh the session, sign out.

#### Scenario: Email verification tested

- **WHEN** a test covers email verification
- **THEN** it starts at sign-up and follows the emailed link

### Requirement: Fake only external systems

Tests MUST NOT mock authmk internals. Replace only external systems: OAuth and OIDC providers, SAML IdPs and HTTP APIs (local fake servers, such as Bypass or a Plug started in the test), email (`Swoosh.Adapters.Test`), SMS (a test sender).

#### Scenario: Social sign-in tested

- **WHEN** a test needs an OAuth provider
- **THEN** it starts a local fake provider

### Requirement: Failure and security paths

Tests SHALL cover wrong credentials, expired and reused tokens, rate limits, CSRF and origin checks, and email-enumeration resistance.

#### Scenario: Token endpoint tested

- **WHEN** an endpoint takes a token
- **THEN** tests cover expired and reused tokens

### Requirement: Database coverage

On a development machine, tests SHALL run on SQLite only (`mix test`) unless told otherwise; CI runs every database. The same suite runs on the others with `AUTHMK_TEST_DB=postgres|mysql|mariadb mix test` after `docker compose up -d postgres mysql mariadb valkey redis` (`compose.yml`); each database gets its own build directory. Tests for one kind of database are tagged `:sqlite` or `:server_database`.

#### Scenario: Schema change on a development machine

- **WHEN** an agent verifies a change locally and was not told otherwise
- **THEN** it runs `mix test` on SQLite only

### Requirement: Redis tests on request

Redis tests SHALL run only when asked: `REDIS_URL=redis://localhost:6379 mix test` (Valkey) and `REDIS_URL=redis://localhost:6380 mix test --only redis` (Redis 8).

#### Scenario: Redis coverage asked for

- **WHEN** the developer asks for Redis tests
- **THEN** both commands run

### Requirement: Fuzz tests for untrusted input

Parsers and decoders for untrusted input (tokens, cookies, JWTs, SAML, SCIM filters, OAuth params) MUST get fuzz tests in `test/fuzz/`: StreamData properties tagged `:fuzz`. `mix fuzz` runs them `FUZZ_RUNS` times each (default 1000). `mix test` excludes them.

#### Scenario: New decoder added

- **WHEN** a change adds a decoder for untrusted input
- **THEN** `test/fuzz/` gets a property for it

### Requirement: Coverage threshold

`mix coverage` MUST pass. It fails below the `test_coverage` threshold (90%) and writes HTML to `cover/`.

#### Scenario: Coverage drops

- **WHEN** coverage falls below 90%
- **THEN** the change gets more tests before it is finished

### Requirement: Example apps follow the library

Both example apps depend on authmk via `{:authmk, path: "../.."}` and MUST always compile and pass their tests against the current library code.

#### Scenario: Library change breaks an example app

- **WHEN** a library change fails an example app's tests
- **THEN** the change is not finished until they pass

### Requirement: Features wired into both example apps

Every user-facing feature SHALL be wired into both example apps the way a real user would (config, router, migrations, plugs; in the Phoenix app also LiveViews and components), with tests: `Plug.Test` against `PlugApp.Router` in `examples/plug_app`, `Phoenix.ConnTest` and `Phoenix.LiveViewTest` in `examples/phoenix_app`.

#### Scenario: New user-facing feature

- **WHEN** a user-facing feature lands in the library
- **THEN** both example apps use it and test it

### Requirement: Example apps set up by authmk's tasks

Example apps SHALL use SQLite and be set up only through authmk's mix tasks (`mix authmk.install`, `mix authmk.gen.migration`). A manual setup step is a bug in authmk or its docs. The apps double as documentation: idiomatic and minimal.

#### Scenario: Setup needs a manual step

- **WHEN** an example app needs a step the mix tasks do not do
- **THEN** authmk or its docs get fixed, not the app
