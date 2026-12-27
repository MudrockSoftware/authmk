# authmk

Plugin-based authentication framework for Elixir, by Mudrock Software LTD.
Website: https://authmk.com. Source: https://github.com/MudrockSoftware/authmk.

## Priorities

1. **Security and stability first.** authmk protects other people's users.
   Safe default, well-tested path, predictable behavior. Fail closed.
2. **Performance second.** Only when (1) loses nothing. Back it with a
   measurement.

## Rules are in OpenSpec

Detail lives in `openspec/specs/<name>/spec.md`. Read the spec before the
work it covers.

| Work | Spec |
| --- | --- |
| Schema, migrations, config, validation, errors, plugins | `architecture` |
| Secrets, tokens, hashing, logs, outbound HTTP, error wording | `security-defaults` |
| Any code | `code-style` |
| Any test, the example apps, fuzz tests, other databases | `testing` |
| `licensed/`, `assets/pages`, `priv/`, `authmk.com`, `examples/` | `repository` |
| Git, docs, changelog, roadmap, writing, finishing | `agent-workflow` |

- List: `openspec list --specs`. Read: `openspec show <name> --type spec`.
- After editing a spec: `openspec validate --specs --strict`.
- Plan a larger change: `openspec new change <name>`, then
  `openspec instructions <artifact> --change <name>` and
  `openspec status --change <name>`. Done: `openspec archive <name>`.
- A new lasting rule goes into its spec. It goes here only if it applies to
  every task.

## Always

- **Git: inspect only.** Allowed: `status`, `log`, `diff`, `show`, `blame`,
  `stash`, `stash pop` (always pop). Never anything that writes history,
  touches a remote or can discard changes.
- **Tests ship with the change.** Every feature and bug fix. Emulation tests
  through public entry points; regression tests for bugs. User-facing
  features also go into both example apps.
- **Architecture is settled.** Ecto only; SQLite, PostgreSQL, MySQL and
  MariaDB; schema declared in config. Do not revisit unless asked.
- **Security defaults.** `Plug.Crypto.secure_compare/2` for secrets. Tokens
  and OTPs stored hashed. No secrets in logs. Outbound HTTP follows no
  redirects. Errors never reveal whether an email or user exists.
- **Write with the caveman skill.** Every document: guides, `README.md`,
  `CHANGELOG.md`, other `.md` files, website text, module docs, code
  comments. Every fact stays; filler goes.
- **Never write "Unreleased".** Upcoming changes go under `## Next` in
  `CHANGELOG.md`. Never choose a version number.
- **Docs follow behavior.** Public change: update `README.md`, module docs,
  guides, `ROADMAP.md`. Tick a roadmap item only when built and tested.

## Commands

- First time: `mix setup` (deps, plus the `.githooks/pre-commit` hook).
- Build: `mix compile`. `mix build` also rebuilds `priv/` with bun.
- Test: `mix test` (SQLite only, unless told otherwise). One file or line:
  `mix test test/path_test.exs:42`. Tests read `AUTHMK_SECRET`, set by
  `test/test_helper.exs`.
- Example apps: `cd examples/plug_app && mix test`,
  `cd examples/phoenix_app && mix test`.
- Fuzz: `mix fuzz`. Coverage: `mix coverage` (fails below 90%).
- Lint: `mix lint` (format, warnings as errors, credo, xref, Dialyzer).
- **Before finishing:** `mix lint` and `mix coverage` pass in the root.
  `mix format` and `mix test` pass in every example app touched.
