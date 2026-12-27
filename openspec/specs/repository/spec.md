# repository Specification

## Purpose

What lives where in the authmk repository, and what must be run or changed together when a part of it changes.

## Requirements

### Requirement: Library and licensed code apart

`lib/` holds the library (MIT). `licensed/` holds features that need a licence key, MIT like the rest: the admin dashboard and its analytics (`licensed/lib`, tests in `licensed/test`). They need `AUTHMK_LICENCE_KEY` outside development (`Authmk.License`). Licensed code SHALL stay in `licensed/`. `lib/` MUST NOT depend on it.

#### Scenario: Core needs dashboard data

- **WHEN** a library change would call into `licensed/`
- **THEN** the dependency is turned around or the code moves

### Requirement: Dashboard UI

The dashboard UI is a SvelteKit app in `licensed/dashboard` (bun). After changing it, `bun run check` SHALL pass there. It follows Mudrock's design guide: colours, British English, sentence case.

#### Scenario: Dashboard page changed

- **WHEN** a file in `licensed/dashboard` changes
- **THEN** `bun run check` runs there and passes

### Requirement: Pages authmk serves

`assets/pages` holds the user-facing pages authmk serves itself (the sign-in error page): a SvelteKit app (bun, MIT). After changing it, `bun run check` SHALL pass there. Its theme in `src/app.css` copies the dashboard's.

#### Scenario: Theme changed

- **WHEN** the theme changes in one place
- **THEN** `assets/pages/src/app.css`, the dashboard's theme and `authmk.com/src/routes/layout.css` change together

### Requirement: Built assets

`priv/pages` and `priv/licensed` are built from those two apps by `mix compile`: a compiler in `mix.exs` runs bun when their sources change. `mix build` rebuilds them stale or not, then compiles. They are not in git and MUST NOT be edited by hand. The Hex package ships them and `licensed/lib`, without the app sources. Building from a checkout needs bun (`mise.toml`).

#### Scenario: Built file looks wrong

- **WHEN** a file under `priv/pages` or `priv/licensed` needs a change
- **THEN** the app source changes and the build produces the file

### Requirement: Website built from the docs

`authmk.com` is the website (introduction, docs, examples, search): a static SvelteKit app (bun), not in the Hex package. Its docs pages are built from `README.md`, `guides/`, `CHANGELOG.md`, `SECURITY.md` and `examples/`. Doc changes SHALL go to those sources, not to the site.

#### Scenario: Docs page needs a fix

- **WHEN** text on a docs page is wrong
- **THEN** the source file is fixed, not the site

### Requirement: New guides get a place

A new guide MUST get a place in `authmk.com/src/lib/docs.ts`. The build fails until it has one.

#### Scenario: Guide added

- **WHEN** a file is added to `guides/`
- **THEN** `authmk.com/src/lib/docs.ts` lists it

### Requirement: Website checks

After changing the site, `bun run check`, `bun run lint` and `bun run build` SHALL pass in `authmk.com`. The build fails on broken links between pages.

#### Scenario: Guide gains a link to another page

- **WHEN** a guide links to another docs page
- **THEN** `bun run build` in `authmk.com` passes

### Requirement: Example apps

`examples/plug_app` is a plain Plug + Bandit + Ecto (SQLite) app that uses authmk. `examples/phoenix_app` is a Phoenix 1.8 + LiveView + Ecto (SQLite) app that uses authmk. The Phoenix app's own `AGENTS.md` SHALL apply to code inside that directory.

#### Scenario: Phoenix example edited

- **WHEN** an agent edits code in `examples/phoenix_app`
- **THEN** it follows `examples/phoenix_app/AGENTS.md` too
