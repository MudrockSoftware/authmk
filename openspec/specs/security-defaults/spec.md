# security-defaults Specification

## Purpose

authmk protects other people's users. These rules decide every trade-off between safety and speed, and set the defaults every change must keep.

## Requirements

### Requirement: Security and stability first

A change SHALL choose the safe default, the well-tested path and the predictable behavior, even when slower or more code. When security and performance conflict, security wins.

#### Scenario: Cache could go stale

- **WHEN** a cache could serve a session after it is revoked
- **THEN** the database round trip stays

#### Scenario: Check cannot complete

- **WHEN** a security check cannot be completed
- **THEN** the request fails closed

### Requirement: Performance second

An optimization SHALL give up nothing from security and stability, and MUST be backed by a measurement.

#### Scenario: Optimization proposed

- **WHEN** a change is made for speed or memory
- **THEN** it comes with a measurement and loses no safety

### Requirement: Secrets compared in constant time

Secrets MUST be compared with `Plug.Crypto.secure_compare/2`.

#### Scenario: Token check

- **WHEN** code compares a presented secret with a stored one
- **THEN** it uses `Plug.Crypto.secure_compare/2`

### Requirement: Tokens and OTPs stored hashed

Tokens and OTPs MUST be stored hashed, even though plain lookups are faster.

#### Scenario: Token issued

- **WHEN** a token or OTP is saved
- **THEN** only its hash reaches the database

### Requirement: No secrets in logs

Secrets, tokens and passwords MUST NOT be logged.

#### Scenario: Request fails

- **WHEN** a failure is logged
- **THEN** the log line carries no secret, token or password

### Requirement: Outbound HTTP does not follow redirects

Outbound HTTP requests MUST NOT follow redirects.

#### Scenario: Provider answers with a redirect

- **WHEN** an outbound request gets a 3xx
- **THEN** authmk does not follow it

### Requirement: No account enumeration

Generic errors MUST NOT reveal whether an email or user exists.

#### Scenario: Sign-in with an unknown email

- **WHEN** sign-in fails for an unknown email
- **THEN** the answer matches the one for a wrong password

### Requirement: Errors carry context, not secrets

Errors SHALL say what failed and why (`%Authmk.Error{code:, message:}`) without leaking secrets.

#### Scenario: Token rejected

- **WHEN** a token is rejected
- **THEN** the error names the failure and does not echo the token
