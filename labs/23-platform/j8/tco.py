"""Build vs buy vs self-host: a three-year total cost of ownership model for one platform capability
(the example: a developer portal for 400 engineers), with a sensitivity check.

Usage: tco.py
EVERY INPUT BELOW IS AN ASSUMPTION invented for the arithmetic; replace them with your own numbers.
The point is the structure: which costs exist, when they occur, and which input flips the decision.
"""
YEARS = 3
A = {
    "engineers": 400,                # developers using the capability
    "loaded_cost_per_fte": 200_000,  # salary + overhead per engineer-year, USD
    # build: a small team builds it, then keeps it alive
    "build_fte_year1": 3.0, "build_fte_after": 1.5,
    # buy: a SaaS licence per developer per year, plus integration and exit work
    "saas_per_dev_year": 360, "buy_integration_fte": 0.5, "buy_ongoing_fte": 0.25, "buy_exit_fte": 1.0,
    # self-host open source: no licence, but people and infrastructure
    "oss_setup_fte": 1.5, "oss_ongoing_fte": 1.0, "oss_infra_year": 24_000,
}

def tco(a):
    fte = a["loaded_cost_per_fte"]
    build = [a["build_fte_year1"] * fte] + [a["build_fte_after"] * fte] * (YEARS - 1)
    buy = [a["engineers"] * a["saas_per_dev_year"] + (a["buy_integration_fte"] if y == 0 else a["buy_ongoing_fte"]) * fte
           for y in range(YEARS)]
    buy_with_exit = buy[:-1] + [buy[-1] + a["buy_exit_fte"] * fte]   # leaving at the end of year 3
    oss = [(a["oss_setup_fte"] if y == 0 else a["oss_ongoing_fte"]) * fte + a["oss_infra_year"] for y in range(YEARS)]
    return {"build": build, "buy": buy, "buy (and exit in year 3)": buy_with_exit, "self-host open source": oss}

def show(a, title):
    t = tco(a)
    print(title)
    for k, v in t.items():
        print(f"  {k:<26} " + "  ".join(f"y{i + 1} ${x:>9,.0f}" for i, x in enumerate(v)) + f"   total ${sum(v):>10,.0f}")
    best = min(("build", "buy", "self-host open source"), key=lambda k: sum(t[k]))
    print(f"  cheapest over {YEARS} years (ignoring exit): {best}\n")
    return best

base = show(A, "Baseline assumptions")

print("Sensitivity: scanning one input at a time over a range (others at baseline), the first value where the cheapest option differs")
for key, lo, hi, step in (("engineers", 50, 3000, 25), ("saas_per_dev_year", 60, 1500, 10),
                          ("loaded_cost_per_fte", 80_000, 400_000, 5_000), ("build_fte_after", 0.25, 4.0, 0.25),
                          ("oss_ongoing_fte", 0.25, 4.0, 0.25)):
    v, flip = lo, None
    while v <= hi:
        b = dict(A, **{key: v})
        t = tco(b)
        best = min(("build", "buy", "self-host open source"), key=lambda k: sum(t[k]))
        if best != base and flip is None:
            flip = (v, best)
        v += step
    print(f"  {key:<22} baseline {A[key]:>9,}  " + (f"cheapest becomes {flip[1]} at {flip[0]:,}" if flip else f"no change between {lo:,} and {hi:,}"))
