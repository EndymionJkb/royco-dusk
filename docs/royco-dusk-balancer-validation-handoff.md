# Royco Dusk / Balancer V3: fixed-point validation and reference implementation

## Purpose

This document is the follow-up to the earlier memo, **“Royco Dusk: resolving the NAV circularity by binary search.”** That memo established the basic fixed-point framing:

$$
x = F\!\left(P\!\left(\frac{x}{N}\right)\right)
$$

where:

- `x` is senior effective NAV
- `N` is senior share supply used as the rate denominator
- `x / N` is the senior share rate
- `P(rate)` is the value of the junior tranche’s Balancer BPT collateral at that senior rate
- `F(jtRawNAV)` is the Royco waterfall/accounting function that returns senior effective NAV

The earlier memo concluded that the circularity should be resolved by binary search / bisection. It also identified the main assumptions that still needed review, especially:

- the exact Balancer/Gyro valuation path,
- the rate-provider design,
- total supply versus effective/external supply,
- whether junior could satisfy coverage using value from senior shares it holds inside its own BPT,
- and whether the result could be implemented cleanly in Solidity.

The current pass did that follow-up work. It reviewed the Lemma A versus Lemma B architecture question, resolved the rate-injection channel, derived the Lemma A valuation, implemented a source-level reference implementation under `src/dusk/`, and validated the result with Foundry tests against Royco accounting and real Balancer Gyro E-CLP math.

## Executive summary

The original binary-search approach remains valid, but the implementation must use the **Lemma A** architecture:

- senior share token is a Balancer `WITH_RATE` token,
- the Dusk kernel implements `IRateProvider.getRate()`,
- `getRate()` returns the senior share rate,
- Balancer applies that rate through token-rate scaling,
- the Gyro E-CLP invariant is computed from rate-scaled live balances,
- the senior rate is **not** also passed as an external E-CLP price.

The fixed point remains:

$$
x = F\!\left(P_A\!\left(\frac{x}{N}\right)\right)
$$

but the correct Lemma A junior valuation is:

$$
P_A(r) = \left\lfloor f \cdot L\!\left(b_{q,\mathrm{raw}} \cdot q,\; b_{s,\mathrm{raw}} \cdot r\right) \cdot g(1) \right\rfloor
$$

where:

- `r = x / N`
- `f = juniorBPT / bptTotalSupply`
- `b_q_raw` is the raw quote-token balance
- `q` is the quote-token rate, or `1` for a standard quote token
- `b_s_raw` is the raw senior-share balance
- `L(...)` is the Gyro E-CLP invariant computed from live/rate-scaled balances
- `g(1)` is the E-CLP fair-reserve value factor at external price ratio `1`
- external E-CLP prices are `[1, 1]` because the senior leg has already been converted into NAV units by Balancer rate scaling

The research pass also found a required economic correction. When junior BPT contains senior shares, part of the BPT value can be self-supported: junior appears to protect senior partly by holding senior shares whose value is itself raised by junior coverage. The fix is to compute a conservative junior value for solvency gates:

$$
y_{\mathrm{raw}} = \frac{\mathrm{ST\_RAW\_NAV}}{N}
$$

$$
\mathrm{seniorReserveNAV}_{\mathrm{fair}}(y^*) = L(y^*) \cdot \hat{y}(1)
$$

$$
V_S = f \cdot \mathrm{seniorReserveNAV}_{\mathrm{fair}}(y^*) \cdot \left(1 - \frac{y_{\mathrm{raw}}}{y^*}\right)
$$

$$
\mathrm{JT\_RAW}_{\mathrm{ext}} = P_A(y^*) - V_S
$$

`P_A(y*)` is still used for the fixed-point solve and the published senior rate. `jtRaw_ext` is used for coverage, max senior deposit, max junior withdrawal, and any other senior-protection gate.

A source-level reference implementation now exists under `src/dusk/`. It uses a cached, non-re-entrant `getRate()` and solves the fixed point in a sync/update path. It was tested with Foundry against real Royco accounting and real Balancer Gyro E-CLP math. The Dusk test suite passes: `44 passed, 0 failed`.

This is a reference implementation for Royco’s team to review and adapt. The remaining production integration decisions are:

1. how to route `jtRaw_ext` into the actual shared accountant enforcement path, and
2. how the production kernel reads live Gyro pool composition and parameters at sync time.

## What changed since the prior memo

The prior memo established the fixed-point framing and bisection method. This pass changes or refines the design in five important ways.

## 1. Lemma A was selected over Lemma B

The open architecture question was how the senior share rate enters the Balancer/Gyro valuation.

### Lemma A: selected

In Lemma A:

- senior share token is a Balancer `WITH_RATE` token,
- the Dusk kernel implements `IRateProvider.getRate()`,
- Balancer applies the rate to the senior token balance before pool math,
- the senior rate changes the live/scaled senior balance,
- the Gyro E-CLP invariant changes as the rate changes,
- external E-CLP price inputs are `[1, 1]`.

This matches the architecture document’s intent: the kernel is the rate provider, and the Vault consumes the rate when it reloads balances and rates.

### Lemma B: rejected as the primary path

In Lemma B:

- senior share token is `STANDARD`,
- the pool invariant is computed from unscaled balances,
- the senior rate is passed as an external E-CLP oracle price,
- the invariant stays constant while the fair-reserve reconstruction changes with price.

Lemma B is simpler to wire in some ways, because the senior rate lives outside the Balancer rate path. But it is not the architecture Royco described, and the research found no reason to prefer it. Lemma A has the cleaner single source of truth: the senior price is the Balancer token rate, and the pool uses that same rate for its invariant, swaps, and LP valuation.

The important rule is that the rate must be injected exactly once. Lemma A injects it through the live balance. Lemma B injects it through the external price. Doing both would double-count.

## 2. The denominator is total senior share supply, not effective/external supply

The original architecture document described a rate based on `effectiveSupply`, meaning external senior shares outside the pool. That denominator is no longer used.

The reference implementation uses:

$$
\mathrm{getRate()} = \frac{\mathrm{solvedSeniorEffectiveNAV} \cdot \mathrm{WAD}}{N}
$$

$$
N = \mathrm{totalSeniorShareSupply} = \mathrm{totalSupply} + \mathrm{protocolFeeShares} + 1
$$

The `+1` is the virtual share convention used by the tranche conversion logic. This matches `RoycoVaultTranche.convertToAssets(1e18).nav`.

This change is not cosmetic. It is required for stability and manipulation resistance.

With the total-supply denominator, the loop-gain term is approximately:

$$
g = \frac{f \cdot b_s}{N}
$$

where:

- `f` is the junior-owned BPT fraction,
- `b_s` is senior-share exposure inside the pool,
- `N` is total senior share supply.

Since the pool cannot contain more senior shares than exist, this keeps the feedback term bounded in normal states. With an external/effective-supply denominator, the denominator can shrink as senior shares move into the pool, which reintroduces composition-dependence and can push the feedback loop toward instability.

The total-supply denominator also avoids a manipulable internal/external distinction. Senior shares are one fungible ERC20; their status cannot safely depend on whether they happen to be inside or outside the pool at a particular moment.

## 3. `getRate()` must be cached, not a live solve

A naive version of Lemma A would make `getRate()` compute the fixed point on demand. The research pass rejects that.

`getRate()` is called by the Balancer Vault during balance/rate reloads, including during state-mutating pool operations. If `getRate()` performed the solve live, it would need to call valuation logic that reads Vault live balances or BPT rates. That can recurse back into the rate path or read transient state during a Vault operation.

The reference implementation instead uses this pattern:

```text
sync/update:
    compute fixed point
    cache solved senior rate

getRate():
    return cached senior rate
```

The reference `getRate()` is a cheap storage read:

```solidity
function getRate() external view returns (uint256) {
    if (_solving) revert GetRateReentered();
    if (!_rateInitialized) revert RateNotInitialized();
    return _cachedSeniorRateWAD;
}
```

The tests verify that `getRate()`:

- returns the cached solved rate,
- reverts before initialization,
- does not call the accountant,
- does not call the solver,
- does not call Balancer Vault live-balance/rate functions,
- rejects re-entrant reads during a solve,
- and costs under 1k gas in the harness.

This is a design refinement from the architecture description: the rate is fresh because sync computes and caches it before use, not because `getRate()` solves recursively during the Vault call.

## 4. The junior BPT valuation changes under Lemma A

The earlier memo reasoned about a conservative BPT valuation `P(rate)` and used the envelope-theorem identity `dV/dy = yb`. That is still useful conceptually, but the implementation path under Lemma A is more specific.

Under Lemma A, the senior rate changes the senior token’s live balance. The E-CLP invariant changes with the rate. The external price ratio remains `1`.

The implemented valuation is:

$$
\mathrm{liveQuote} = b_{q,\mathrm{raw}} \cdot q
$$

$$
\mathrm{liveSenior} = b_{s,\mathrm{raw}} \cdot r
$$

$$
L = \mathrm{GyroECLPMath.calculateInvariantWithError}\!\left([\mathrm{liveQuote}, \mathrm{liveSenior}]\right)
$$

$$
L_{\mathrm{down}} = \mathrm{invariant} - \mathrm{error}
$$

$$
\mathrm{TVL} = \mathrm{EclpLPOracleTVL}\!\left(\mathrm{params},\; \mathrm{derived},\; L_{\mathrm{down}},\; \mathrm{prices}=[1,1]\right)
$$

$$
P_A(r) = \left\lfloor \frac{\mathrm{juniorBPT}}{\mathrm{bptTotalSupply}} \cdot \mathrm{TVL} \right\rfloor
$$

Equivalently:

$$
P_A(r) = \left\lfloor f \cdot L\!\left(b_{q,\mathrm{raw}} \cdot q,\; b_{s,\mathrm{raw}} \cdot r\right) \cdot g(1) \right\rfloor
$$

The implementation uses real Balancer Gyro math through a pinned `lib/balancer-v3-monorepo` submodule. It calls the production `GyroECLPMath` invariant code and a verbatim copy of the relevant `EclpLPOracle` TVL reconstruction. It does not use the Lemma B “constant invariant, changing price” model except in comparison tests.

The implementation validates that:

- changing the senior rate changes the live senior balance,
- changing the live senior balance changes the invariant,
- `P_A(rate)` is monotone in the rate,
- the external price ratio remains `[1, 1]`,
- the senior rate is not double-counted,
- quote-token rates work when the quote token is also rate-bearing,
- and rounding is conservative.

## 5. Coverage must strip self-supported senior-share value

The most important economic finding is the self-coverage issue.

The fixed-point solve can be numerically correct while still overstating senior protection. This happens when junior’s BPT contains senior shares. If junior is covering senior losses, the solved effective senior rate `y*` can be above the raw backing rate `y_raw`. The junior BPT then marks its in-pool senior-share exposure at `y*`, even though that value partly exists only because junior is providing the coverage.

That self-supported value should not count toward the junior buffer for coverage gates.

The conservative correction is:

$$
y_{\mathrm{raw}} = \frac{\mathrm{ST\_RAW\_NAV}}{N}
$$

$$
\mathrm{seniorReserveNAV}_{\mathrm{fair}}(y^*) = L(y^*) \cdot \hat{y}(1)
$$

$$
V_S = f \cdot \mathrm{seniorReserveNAV}_{\mathrm{fair}}(y^*) \cdot \left(1 - \frac{y_{\mathrm{raw}}}{y^*}\right)
$$

$$
\mathrm{JT\_RAW}_{\mathrm{ext}} = P_A(y^*) - V_S
$$

The equivalent share-count form is:

$$
V_S = f \cdot b_{s,\mathrm{reconstructed}}(y^*) \cdot \left(y^* - y_{\mathrm{raw}}\right)
$$

where:

$$
b_{s,\mathrm{reconstructed}}(y^*) = \frac{\mathrm{seniorReserveNAV}_{\mathrm{fair}}(y^*)}{y^*}
$$

For Lemma A, the NAV-reserve form is more natural because the senior leg is already rate-scaled inside the invariant.

Rounding should favor senior:

- round `V_S` up,
- round `jtRaw_ext` down,
- clamp safely at zero if needed.

The reference implementation keeps the two valuations separate:

$$
P_A(y^*) = \text{full fair BPT value used for the fixed-point solve and published rate}
$$

$$
\mathrm{JT\_RAW}_{\mathrm{ext}} = \text{conservative junior value used for coverage / max gates}
$$

This distinction is important. The senior rate can still be based on the full self-consistent pool value, while solvency gates avoid counting junior’s own self-supported senior exposure as protection.

## Final architecture

The validated reference architecture is:

```text
Senior share token: Balancer WITH_RATE
Rate provider: Dusk kernel
getRate(): cached solved senior rate

sync/update:
    read pool state and accounting checkpoint
    solve x = F(P_A(x / N)) by integer bisection
    cache senior rate = x / N

Balancer pool operations:
    Vault calls getRate()
    Vault scales senior token live balance by cached rate
    Gyro E-CLP math uses the rate-scaled balance

coverage / limit gates:
    compute V_S
    use jtRaw_ext = P_A - V_S
```

## Fixed-point solve

The solver uses:

$$
E(x) = F\!\left(P_A\!\left(\frac{x}{N}\right)\right) - x
$$

and finds `E(x) = 0` by integer bisection.

The implementation includes fail-closed guards:

- bracket must have a sign change,
- max iterations are capped,
- residual must be within tolerance,
- failed solve does not publish a stale rate,
- `getRate()` reverts if no rate has been initialized.

The default bracket is the rate range implied by E-CLP bounds, mapped into senior effective NAV:

$$
x \in \left[\frac{N}{\beta},\; \frac{N}{\alpha}\right]
$$

In production, the bracket should be seeded/narrowed around the operating estimate and the iteration count should likely be fixed for deterministic gas.

## Reference implementation

The source-level reference implementation is isolated under:

```text
src/dusk/
```

Files:

| File | Role |
| --- | --- |
| `src/dusk/DuskKernel.sol` | Rate provider, fixed-point solver, cached `getRate()`, conservative gate previews |
| `src/dusk/DuskEclpValuation.sol` | Lemma A `P_A(rate)`, fair senior reserve, live-balance scaling, Gyro math integration |
| `src/dusk/DuskCoverageLib.sol` | `V_S`, `jtRaw_ext`, conservative coverage / max-deposit / max-withdrawal math |
| `src/dusk/interfaces/IRateProvider.sol` | `getRate()` interface, ABI-compatible with Balancer’s rate provider interface |

The implementation is intentionally isolated. It does not modify shared Dawn contracts.

The Balancer dependency is pinned as a submodule:

```text
lib/balancer-v3-monorepo
commit: 80fd29ce4eb627139694db7fef5aba355759d303
```

Relative remappings point to the required Balancer packages. There are no absolute local paths.

## Validation results

The Foundry validation suite covers the Lemma A valuation, fixed-point solver, cached rate provider, self-coverage correction, and regression behavior.

Command:

```bash
forge test --match-path "test/dusk/*"
```

Result:

```text
44 passed, 0 failed
```

Coverage includes:

- `getRate()` returns cached rate and does not solve live,
- `getRate()` does not call the accountant or Vault live-balance/rate functions,
- re-entrant reads during a solve are rejected,
- senior rate changes live/scaled senior balance and therefore changes the invariant,
- external price ratio remains `[1, 1]`,
- no senior-rate double-counting,
- `P_A(rate)` is monotone and conservative,
- fixed-point solver converges or fails closed,
- no stale rate is published after a failed solve,
- self-supported value `V_S` is positive only when senior is being propped above raw backing,
- `jtRaw_ext <= P_A`,
- share-heavy coverage case passes uncorrected but fails correctly after the self-coverage correction,
- quote-rich cases do not falsely fail after the correction,
- existing Royco accounting behavior is not changed outside the Dusk path.

Additional validation:

```text
forge build -> exits 0
```

The existing non-Dusk suite reports the same environment-dependent fork-test failures as baseline because `MAINNET_RPC_URL` is not set. No shared source files were modified.

The Solidity `P_A` implementation matches the high-precision Python Lemma A model to approximately `3.9e-15` relative error.

## What remains reference-level versus production-level

The reference implementation validates the math and rate architecture. Royco still needs to decide how to integrate it into the production codebase.

Production-ready as reference logic:

- Lemma A `P_A(rate)` using real Gyro math,
- cached, non-re-entrant `getRate()`,
- sync/solve/cache pattern,
- integer bisection with fail-closed guards,
- `V_S` and `jtRaw_ext` formulas,
- conservative coverage / deposit / withdrawal gate logic.

Still to integrate:

1. **Shared-accountant enforcement**

   The reference kernel computes and applies `jtRaw_ext` through its own conservative gate methods. The existing shared accountant enforcement path still uses the uncorrected junior effective NAV. Production must route the conservative value into the actual gate that enforces coverage and limits senior deposits / junior withdrawals.

   There are two likely options:

   - the kernel computes `jtRaw_ext` and passes the conservative value into the enforcing call, or
   - the accountant accepts an optional self-support adjustment such as `jtSelfSupportNAV`.

   Any shared-accountant change should preserve existing Dawn behavior when the correction is zero or not enabled.

2. **Live pool composition**

   The reference implementation takes raw pool balances, BPT amounts, and E-CLP parameters as configuration. A production kernel should read those values from the live Gyro pool / Vault at sync time.

   This should not happen inside `getRate()`. `getRate()` should remain a cached read.

3. **Final solver policy**

   The reference implementation uses default bracket/tolerance settings. Production should finalize:

   - bracket construction,
   - tolerance,
   - fixed iteration count,
   - rounding policy,
   - and failure behavior.

4. **Pool topology assumption**

   The solve is one-dimensional only if senior raw NAV is independent of the pool. That assumes senior capital does not itself enter the same pool. If senior capital can enter the pool, the system becomes a coupled fixed point and needs a separate analysis.

5. **Audit and integration review**

   This is a reference implementation, not audited production code. The math and architecture are validated, but final contract boundaries, gas profile, failure modes, and integration with Royco’s production kernel/accountant should be reviewed by Royco and auditors.

## Known risks and guardrails

## Loop gain near one

If junior owns nearly all BPT and nearly all senior shares sit in the pool, the feedback term approaches one. The solver must fail closed if the bracket does not contain a valid sign change or if convergence conditions are not met.

## Self-supported coverage

Until `jtRaw_ext` is wired into the actual production enforcement path, coverage can still be overstated by junior’s in-pool senior-share exposure. This is the main integration item.

## Rounding

`P_A` uses the Gyro `inv - err` convention and floors the junior BPT value. The self-support correction rounds `V_S` up and `jtRaw_ext` down. Final parameters and dust tolerances should be reviewed together.

## Ultra-dust pools

The invariant can underflow for microscopic pool balances. Balancer minimum-balance constraints should keep production pools far above this region, but the implementation should still have sensible min-liquidity or fail-closed behavior.

## Vault timing

`getRate()` must remain a cached storage read. It should never call Vault live-balance/rate functions, `getBptRate`, or the E-CLP oracle from inside the rate-provider path.

## Assumptions for Royco / partner-facing explanations

- The senior share token is registered as a Balancer `WITH_RATE` token.
- The Dusk kernel is the senior share token’s rate provider.
- The rate denominator is total senior share supply, including protocol-fee shares and the virtual share.
- The junior BPT is valued using fair reserves implied by invariant and external price ratio, not by live spot composition.
- Under Lemma A, the external E-CLP prices for the senior/quote pair are `[1, 1]`; the senior rate is already reflected in the live senior balance.
- If the quote token is also rate-bearing, its rate scales the quote live balance; the external price ratio still remains `1`.
- Coverage and withdrawal/deposit gates must exclude self-supported senior-share value held inside junior BPT.
- The solve fails closed if its assumptions are violated.
- The one-dimensional solve assumes senior capital does not enter the same pool.

## How to apply and run the reference patch

This patch is a git format-patch series and includes both:

* the .gitmodules entry for Balancer V3
* the lib/balancer-v3-monorepo submodule gitlink pinned to commit 80fd29ce4eb627139694db7fef5aba355759d303

Apply it with git am, then initialize the submodule:

```bash
git am dusk-balancer-reference-implementation.patch
git submodule update --init --recursive
forge test --match-path "test/dusk/*"
```

If git am fails because the local branch has diverged from the patch base, abort and apply manually:

```bash
git am --abort
git apply --index dusk-balancer-reference-implementation.patch
git submodule update --init --recursive
forge test --match-path "test/dusk/*"
```

## Recommended next steps

1. Review the `src/dusk` reference implementation and test suite.
2. Decide how `jtRaw_ext` should enter the production accountant / kernel enforcement path.
3. Replace configured pool state in the reference kernel with live Gyro pool/Vault reads at sync time.
4. Finalize bracket, tolerance, iteration count, and fail-closed policy.
5. Run the suite on Royco’s environment and add scenario-specific tests for intended Dusk markets.
6. Audit the final production integration before deployment.

## Bottom line

The original binary-search solution remains the right core approach. The follow-up work resolves the important implementation details:

- Lemma A is the correct rate-injection channel.
- The denominator should be total senior share supply.
- `getRate()` should return a cached solved rate.
- `P_A(rate)` should use rate-scaled balances and Gyro invariant math with external prices `[1, 1]`.
- Coverage and max-gate logic must strip self-supported senior-share value via `jtRaw_ext`.
- The reference implementation validates these choices against real Royco accounting and real Balancer Gyro math.

The package should be treated as a source-level reference implementation and validation suite for Royco to review, adapt, test, and audit.
