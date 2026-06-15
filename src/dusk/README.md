# Dusk / Balancer V3 senior-rate reference implementation

Reference implementation for Royco review of the Dusk senior-rate path on Balancer V3. This is not a
production-complete deployment: the math and the safety mechanisms are implemented and tested, and what remains is
integration adapters and risk-parameter calibration (listed at the end).

All of the Dusk code lives in `src/dusk` and `test/dusk`.

## Run the tests

```bash
forge test --match-path "test/dusk/*"
```

84 tests, all passing, against the real `RoycoAccountant` waterfall and the real Balancer Gyro E-CLP math. No fork RPC
is required (the suite deploys a real accountant and YDM in-process).

## How it works

The senior tranche share token is a Balancer V3 `WITH_RATE` token, and `DuskKernel` is its rate provider. The senior
rate is the fixed point of `x = F(P_A(x / N))`, solved by integer bisection, where:

- `F` is the Royco loss waterfall (`RoycoAccountant.previewSyncTrancheAccounting`),
- `P_A` is the Gyro E-CLP fair value of the junior tranche's BPT (`DuskEclpValuation`, built on the pinned
  `lib/balancer-v3-monorepo`),
- `N` is the total senior share supply including protocol-fee shares (the same denominator `convertToAssets` uses).

The senior rate enters the junior BPT value exactly once, through Balancer's token-rate scaling.

## What's in this folder

- `DuskKernel.sol`: rate provider, fixed-point solver, and the coverage / limit previews.
- `DuskEclpValuation.sol`: `P_A`, the Gyro E-CLP fair value, on the real Balancer math.
- `DuskRateRefreshHook.sol`: Balancer hook that re-solves the rate in the same transaction as each swap, add, and
  remove.
- `DuskCoverageLib.sol`: the diagnostic self-support value `V_S` (reporting only).
- `DuskLiveCompositionLib.sol`: read-only live-vs-fair composition diagnostics.
- `DuskRedemptionExecutor.sol`: the redemption (withdrawal) recursion sizing (the second fixed point): the entitlement,
  the senior-value fraction `rho`, the cleaning series, and the single-asset remove.
- `interfaces/`: the rate provider, the pool-state source, and the senior NAV source.
- `../../test/dusk/`: the suite, including the stale-rate drain regression and the self-coverage tests.

## Key design points

- **Denominator.** `N = totalSupply + protocol-fee shares`, with no `+1` virtual share.
- **Self-coverage.** Coverage and the deposit/withdrawal limits are measured against the post-waterfall
  `JT_EFFECTIVE_NAV` directly. NAV conservation already values the junior's own in-pool senior shares at their backing
  rate, so `V_S` is never subtracted (doing so would double-count). `V_S` is kept only as a diagnostic.
- **Rate freshness.** The cached rate is re-solved in the before-hook of every swap, add, and remove, against a live
  senior NAV, so an operation never trades on a rate left over from an earlier transaction. If the solve cannot produce
  a valid rate, the operation reverts.
- **Price bracket.** `[N/beta, N/alpha]` is the range of rates the pool can represent, not an economic guarantee. A
  large senior loss can push the true rate outside it; the solver then reverts rather than returning an edge value or
  reusing the old rate.
- **Loop-gain guard.** A configurable check (`f * phi`) that the rate solve lands on a single, stable answer; it reverts
  on the degenerate corner.
- **Live composition.** Fair value is kept for the coverage checks, since that is what makes it hard to manipulate. The
  gap between credited and realizable stablecoins is handled by `beta`, not by an instantaneous live cap; the
  live-composition numbers are diagnostics only.

## Open items for production

- A pool-state adapter that reads raw (non-rate-recursive) balances from the live Gyro pool and Vault.
- A per-market senior NAV source and its staleness policy.
- The loop-gain threshold (the margin below 1, or a check at the bracket ends) and any cap on the junior's BPT share.
- `beta` calibration per market, and whether to add a slow, time-weighted composition check.
- Deployment and registration validation (the trusted factory, the `[1, 1]` external price convention).

## Further reading

The detailed writeup (e.g., the corrections addendum) is shared separately.
