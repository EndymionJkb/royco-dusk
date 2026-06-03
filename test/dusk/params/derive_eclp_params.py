#!/usr/bin/env python3
"""
Generate Balancer V3 Gyro E-CLP `DerivedEclpParams` (38-decimal) from `EclpParams` (18-decimal), so the Dusk
prototype can build a WIDE-range pool (matching analysis/dusk_design_a.py: alpha=0.5, beta=1.5, phi=pi/4, lambda=4)
for which the real on-chain GyroECLPMath can be exercised.

The off-chain derivation is NOT in the local monorepo (only typechain bindings were found), so the formulas below
are derived directly from the on-chain reconstruction in GyroECLPMath.calcAtAChi:
    (A chi)_y = lambda*u + v,   (A chi)_x = w/lambda + z
with chi = ( (A^{-1} tau(beta))_x , (A^{-1} tau(alpha))_y ).  Expanding A and A^{-1} (Balancer's convention
A = [[c/lambda, -s/lambda],[s, c]], A^{-1} = [[lambda*c, s],[-lambda*s, c]]) gives:
    u = c*s*(tauBeta.x - tauAlpha.x)
    v = s^2*tauBeta.y + c^2*tauAlpha.y
    w = c*s*(tauBeta.y - tauAlpha.y)
    z = c^2*tauBeta.x + s^2*tauAlpha.x
    dSq = c^2 + s^2
where tau(p)=eta(zeta(p)), zeta/eta exactly as in GyroECLPMath.{zeta,eta}.  All derived values are stored *1e38.

VALIDATION: the script first reproduces the mainnet fixture (pool 0x2191df..., from GyroEclpPoolDeployer.sol). If the
recomputed (tauAlpha, tauBeta, u, v, w, z, dSq) match the fixture's stored 38-decimal integers to high precision, the
formulas are confirmed. It then emits Solidity literals for the wide pool.

Run: analysis/.venv/bin/python test/dusk/params/derive_eclp_params.py
"""
import mpmath as mp

mp.mp.dps = 80
ONE = mp.mpf(10) ** 18
ONE_XP = mp.mpf(10) ** 38


def to18(x):
    return mp.mpf(x) / ONE


def mulA(c, s, lam, tx, ty):
    # Balancer A = [[c/lambda, -s/lambda],[s, c]]
    return ((c * tx - s * ty) / lam, s * tx + c * ty)


def zeta(c, s, lam, px):
    ndx, ndy = mulA(c, s, lam, mp.mpf(-1), px)
    return -ndy / ndx


def eta(pxc):
    z = mp.sqrt(1 + pxc * pxc)
    return (pxc / z, mp.mpf(1) / z)


def tau(c, s, lam, px):
    return eta(zeta(c, s, lam, px))


def derive(alpha18, beta18, c18, s18, lam18):
    """Inputs are integer 18-dec (wei) strings/ints. Returns dict of 38-dec integers."""
    alpha, beta = to18(alpha18), to18(beta18)
    c, s, lam = to18(c18), to18(s18), to18(lam18)
    tA = tau(c, s, lam, alpha)
    tB = tau(c, s, lam, beta)
    u = c * s * (tB[0] - tA[0])
    v = s * s * tB[1] + c * c * tA[1]
    w = c * s * (tB[1] - tA[1])
    z = c * c * tB[0] + s * s * tA[0]
    dSq = c * c + s * s

    def xp(x):
        return int(mp.nint(x * ONE_XP))

    return dict(
        tauAlphaX=xp(tA[0]), tauAlphaY=xp(tA[1]),
        tauBetaX=xp(tB[0]), tauBetaY=xp(tB[1]),
        u=xp(u), v=xp(v), w=xp(w), z=xp(z), dSq=xp(dSq),
    )


# ---- mainnet fixture (pool 0x2191df821c198600499aa1f0031b1a7514d7a7d9) ----
FIXTURE_PARAMS = dict(alpha=998502246630054917, beta=1000200040008001600,
                      c=707106781186547524, s=707106781186547524, lam=4000000000000000000000)
FIXTURE_DERIVED = dict(
    tauAlphaX=-94861212813096057289512505574275160547, tauAlphaY=31644119574235279926451292677567331630,
    tauBetaX=37142269533113549537591131345643981951, tauBetaY=92846388265400743995957747409218517601,
    u=66001741173104803338721745994955553010, v=62245253919818011890633399060291020887,
    w=30601134345582732000058913853921008022, z=-28859471639991253843240999485797747790,
    dSq=99999999999999999886624093342106115200,
)


def reldiff(a, b):
    a, b = mp.mpf(a), mp.mpf(b)
    if b == 0:
        return abs(a)
    return abs(a - b) / abs(b)


def validate_fixture():
    got = derive(FIXTURE_PARAMS["alpha"], FIXTURE_PARAMS["beta"], FIXTURE_PARAMS["c"], FIXTURE_PARAMS["s"], FIXTURE_PARAMS["lam"])
    print("=== Validation against mainnet fixture 0x2191df... ===")
    worst = mp.mpf(0)
    for k in FIXTURE_DERIVED:
        rd = reldiff(got[k], FIXTURE_DERIVED[k])
        worst = max(worst, rd)
        flag = "OK" if rd < mp.mpf("1e-15") else "**DIFF**"
        print(f"  {k:10s} got={got[k]:>42d}  fixture={FIXTURE_DERIVED[k]:>42d}  reldiff={float(rd):.2e} {flag}")
    print(f"  worst relative diff = {float(worst):.2e}  ({'FORMULAS CONFIRMED' if worst < mp.mpf('1e-15') else 'MISMATCH'})")
    return worst


def emit_solidity(name, alpha18, beta18, c18, s18, lam18):
    d = derive(alpha18, beta18, c18, s18, lam18)
    print(f"\n=== Solidity literals: {name} ===")
    print(f"// EclpParams: alpha={alpha18}, beta={beta18}, c={c18}, s={s18}, lambda={lam18}")
    print(f"p = IGyroECLPPool.EclpParams({{alpha: {alpha18}, beta: {beta18}, c: {c18}, s: {s18}, lambda: {lam18}}});")
    print("d = IGyroECLPPool.DerivedEclpParams({")
    print(f"    tauAlpha: IGyroECLPPool.Vector2({d['tauAlphaX']}, {d['tauAlphaY']}),")
    print(f"    tauBeta: IGyroECLPPool.Vector2({d['tauBetaX']}, {d['tauBetaY']}),")
    print(f"    u: {d['u']}, v: {d['v']}, w: {d['w']}, z: {d['z']}, dSq: {d['dSq']}")
    print("});")
    return d


if __name__ == "__main__":
    validate_fixture()
    # Wide pool matching analysis/dusk_design_a.py: alpha=0.5, beta=1.5, phi=pi/4 (c=s), lambda=4.
    C = S = 707106781186547524  # cos(pi/4) rounded to 18 dec (same as the fixture's c,s)
    emit_solidity("WIDE (0.5, 1.5, pi/4, lambda=4)", 500000000000000000, 1500000000000000000, C, S, 4000000000000000000)
