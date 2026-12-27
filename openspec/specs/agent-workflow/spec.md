# agent-workflow Specification

## Purpose

How agents work in this repository: what they may do with git, which docs they keep current, how they write, and what must pass before work is finished.

## Requirements

### Requirement: Git is read-only for agents

Git history belongs to the developer. Agents MAY use only `git status`, `git log`, `git diff`, `git show`, `git blame`, `git stash` and `git stash pop`, to inspect code and compare behavior. Agents MUST NOT run `commit` (`--amend` included), `push`, `pull`, `fetch`, `merge`, `rebase`, `cherry-pick`, `reset`, `checkout`, `switch` or `restore` on files, `clean`, `stash drop`/`clear`, create or delete branches or tags, or change git config.

#### Scenario: Work is finished

- **WHEN** an agent finishes a change
- **THEN** it leaves the commit to the developer

#### Scenario: Agent compares old and new behavior

- **WHEN** an agent stashes changes to test the old behavior
- **THEN** it pops the stash, so the working tree ends as it was found

### Requirement: Docs follow public behavior

A change to public behavior SHALL update `README.md`, the module docs and `ROADMAP.md`.

#### Scenario: Option added

- **WHEN** a change adds a public option
- **THEN** its module docs and the guides that cover it are updated in the same change

### Requirement: Roadmap ticks

The feature plan is `ROADMAP.md`. An item SHALL be ticked only when implemented and covered by tests.

#### Scenario: Feature built without tests

- **WHEN** a roadmap item is implemented but untested
- **THEN** it stays unticked

### Requirement: Changelog

Upcoming changes SHALL go under `## Next` in `CHANGELOG.md`, with no status after it. The developer renames the heading to the version (`## 1.2.0`) when releasing. Agents MUST NOT choose a version number.

#### Scenario: Change to record

- **WHEN** a change needs a changelog entry
- **THEN** the entry goes under `## Next`

### Requirement: Never "Unreleased"

"Unreleased", "unreleased" and "not yet released" MUST NOT appear anywhere: `CHANGELOG.md`, the README, guides, module docs. Docs ship as written, so the released version would still say it.

#### Scenario: Doc mentions a feature not yet in a release

- **WHEN** a doc describes a feature not yet in a release
- **THEN** it describes it as it is, with no release status

### Requirement: Terse writing

Every document SHALL be written with the caveman skill: guides, `README.md`, `CHANGELOG.md`, other `.md` files, website text, module docs, code comments. Every fact stays; filler goes. Code, commands, paths, names and numbers stay exact.

#### Scenario: Guide section added

- **WHEN** an agent writes or edits a guide, a comment or website text
- **THEN** it applies the caveman skill to that text

### Requirement: Gates before finishing

Before finishing, `mix lint` and `mix coverage` MUST pass in the root, and `mix format` plus `mix test` MUST pass in every example app touched. `mix lint` runs format, `compile --warnings-as-errors`, `credo --strict`, an xref compile-cycle check (zero allowed) and Dialyzer; the pre-commit hook runs it.

#### Scenario: Library change done

- **WHEN** an agent has finished a library change
- **THEN** `mix lint` and `mix coverage` pass in the root before it reports done

### Requirement: Rules live in specs

Project rules SHALL live in `openspec/specs/`. `AGENTS.md` stays a short index plus the rules that apply to every task. After editing a spec, `openspec validate --specs --strict` MUST pass.

#### Scenario: New project rule

- **WHEN** the developer gives a lasting rule
- **THEN** it goes into the matching spec, and into `AGENTS.md` only if it applies to every task
