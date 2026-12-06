# Security policy

## Status

This repo is **unaudited and not deployed**. It holds a design spec and Solidity interfaces
only; no contract built from it runs on any network. Do not use it in production.

## Reporting a vulnerability

Report vulnerabilities privately through GitHub private vulnerability reporting:

1. Open the repo's **Security** tab.
2. Choose **Report a vulnerability**
   ([direct link](https://github.com/Cointmu-ORG/CointMU-Contracts/security/advisories/new)).
3. Describe the issue, the affected file or spec section, and how to reproduce it.

Do not open a public issue, pull request or discussion for a vulnerability.

The maintainers aim to acknowledge a report within 7 days. Fixes are coordinated in a private
security advisory and published once a fix is available.

## Scope

- Design flaws in `docs/` (accounting, oracle trust, withdrawals, commission, upgrades).
- The Solidity interfaces in `src/interfaces/`.
- The CI workflows in `.github/workflows/`.

Out of scope until there is a deployment: anything about live networks or deployed addresses.
