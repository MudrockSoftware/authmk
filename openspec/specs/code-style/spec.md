# code-style Specification

## Purpose

Code must be small and readable by a human debugging it, possibly during an incident. Code someone can read and trust is part of security.

## Requirements

### Requirement: Obvious over clever

Code SHALL use the obvious solution, clear names over abbreviations, and explicit control flow: no hidden side effects, no logic hidden in macros or process dictionaries.

#### Scenario: Two ways to write it

- **WHEN** a clever form and an obvious form both work
- **THEN** the obvious form is used

### Requirement: Small units, visible paths

Functions and modules SHALL be small, one job each. A function that needs a comment to explain its sections SHALL be split. Pattern matching and `with` SHALL make the happy path and each failure path easy to see.

#### Scenario: Function grows sections

- **WHEN** a function needs comments to mark its parts
- **THEN** it is split into functions

### Requirement: Nothing before it is needed

Abstractions, options and dependencies SHALL NOT be added until a real need exists. Dead code SHALL be deleted, not commented out.

#### Scenario: Code no longer used

- **WHEN** code has no caller
- **THEN** it is deleted

### Requirement: OTP first

A needed capability SHALL come from Erlang/OTP first (`xmerl` for XML, `public_key` and `crypto` for certificates and signatures). Only when OTP lacks it: an Elixir library, then a popular, maintained hex.pm package, checked for open advisories.

#### Scenario: Change needs XML parsing

- **WHEN** a change needs XML
- **THEN** it uses `xmerl`, not a new dependency

### Requirement: Elixir conventions

Code SHALL target Elixir `~> 1.20` and follow `mix format`. Public modules and functions get `@moduledoc`, `@doc` and `@spec`. Internal modules get `@moduledoc false`.

#### Scenario: New public function

- **WHEN** a public function is added
- **THEN** it has `@doc` and `@spec`

### Requirement: Thin macros

Macros SHALL stay thin: `use Authmk` validates config and builds a registry. Logic lives in plain functions.

#### Scenario: Macro needs logic

- **WHEN** a macro needs more than validation and registration
- **THEN** the logic goes into a plain function the macro calls
