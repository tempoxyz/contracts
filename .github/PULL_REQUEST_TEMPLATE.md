## What and why

<!-- What changes, and why. Link related issues. -->

## Validation

<!-- Commands you ran and their results. Name any checks you could not run. -->

- [ ] `pnpm verify` passes.
- [ ] The owning document is updated for any behavior change.

## Contract review

<!-- For contract changes, answer each question. -->

1. Where does every asset sit before, during, and after the call?
2. Which role can redirect or strand backing?
3. Does active EarnShare supply remain aligned with active engine shares, with pending claims excluded from both?
4. Can a failed external call leave accounted funds rescueable or double-claimable?
5. Does the change create a new public link between private actions?
6. Is the behavior tested at the real venue boundary, not only with a permissive mock?
7. Can any deposit, loss, valuation spike, rounding cadence, or configuration change overcharge positive-accrual fees?

Report security vulnerabilities privately ([SECURITY.md](https://github.com/tempoxyz/contracts/blob/main/SECURITY.md)), not in a pull request.
