# Pull Request

## Description

Provide a clear and concise description of the changes in this pull request and the
motivation behind them.

## Related Issues

Link any issues this pull request addresses (for example, `Closes #123`).

## Type of Change

- [ ] Bug fix (non-breaking change that fixes an issue)
- [ ] New feature (non-breaking change that adds functionality)
- [ ] Breaking change (changes an interface, ABI, event, error or documented behavior)
- [ ] Documentation or spec update
- [ ] Build, CI, or tooling change

## Checklist

- [ ] I have described my changes clearly above.
- [ ] I have linked any related issues.
- [ ] `forge fmt --check` and `forge build` pass.
- [ ] Interface and ABI changes are listed below, each marked breaking or non-breaking
      (functions, events, errors, structs, constants). Write "none" if there are none.
- [ ] `docs/staking-pool-spec.md` is updated if behavior changes.
- [ ] The threat model (spec section 12.5) is updated if this adds an attack surface.
- [ ] New `.sol` files start with `// SPDX-License-Identifier: MIT`.
- [ ] No secrets, private keys, mnemonics or internal IP addresses/hostnames are committed.

## Interface and ABI Changes

List each changed function, event, error or struct, and whether it is breaking. Write "none" if
there are none.

## Notes

Add test output, gas numbers, or additional context for reviewers if relevant.
