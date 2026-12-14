#!/usr/bin/env python3
"""Cost per 1,000 requests (and per 1M generated tokens) from the load-test results. Laptop or VM, stdlib only.

    python3 scripts/cost-per-1k.py                       # every results/raw/*/k6-summary.json
    python3 scripts/cost-per-1k.py t2-baseline t3-ramp   # chosen tests
    python3 scripts/cost-per-1k.py --price 0.684 --overhead 0.0155 --markdown

cost per 1k requests  = $/hour / (requests/s * 3600) * 1000
cost per 1M tokens    = $/hour / (generated tokens/s * 3600) * 1e6
Assumes the GPU node is kept busy at that load level the whole hour (a lower bound for real traffic, which has
idle time). Throughput per stage comes from k6 (client side: completed requests / stage seconds); if
prom-summary.json exists (scripts/collect-results.sh), the server-side req/s and tok/s are shown next to it.
--price: EC2 On-Demand g4dn.xlarge, ap-southeast-2 (Sydney), Linux, USD/h (check the AWS price list).
--overhead: other per-hour costs to add, e.g. 80 GB gp3 + Elastic IP (default 0 = instance only).
"""
import argparse
import glob
import json
import os
import sys

DEFAULT_PRICE = 0.684   # USD/h, g4dn.xlarge On-Demand, Sydney (ADR-14)


def per_1k(price_h, req_s):
    return price_h / (req_s * 3600) * 1000 if req_s and req_s > 0 else None


def per_1m_tok(price_h, tok_s):
    return price_h / (tok_s * 3600) * 1e6 if tok_s and tok_s > 0 else None


def load(path):
    try:
        with open(path) as f:
            return json.load(f)
    except (OSError, ValueError):
        return None


def rows_for(test_dir, price_h):
    k6 = load(os.path.join(test_dir, "k6-summary.json"))
    if not k6:
        return []
    prom = load(os.path.join(test_dir, "prom-summary.json")) or {}
    prom_by_name = {w.get("name"): w.get("prom", {}) for w in prom.get("windows", [])}
    test = os.path.basename(os.path.normpath(test_dir))
    rows = []
    for s in k6.get("stages", []):
        p = prom_by_name.get(s["stage"], {})
        rows.append({
            "test": test,
            "stage": s["stage"],
            "vus": s["vus"],
            "requests": s["requests"],
            "error_rate": s.get("error_rate"),
            "p95_s": s.get("p95_s"),
            "req_s": s["req_per_s"],
            "tok_s": s["gen_tokens_per_s"],
            "server_req_s": p.get("req_per_s"),
            "server_tok_s": p.get("gen_tokens_per_s"),
            "usd_per_1k_req": per_1k(price_h, s["req_per_s"]),
            "usd_per_1m_tok": per_1m_tok(price_h, s["gen_tokens_per_s"]),
            "max_tokens": k6.get("request", {}).get("max_tokens"),
        })
    return rows


def fmt(x, d):
    return "-" if x is None else f"{x:.{d}f}"


def main():
    ap = argparse.ArgumentParser(description="Cost per 1k requests from results/raw/<test>/k6-summary.json")
    ap.add_argument("tests", nargs="*", help="test names (default: all in results/raw)")
    ap.add_argument("--price", type=float, default=DEFAULT_PRICE, help=f"instance USD/hour (default {DEFAULT_PRICE})")
    ap.add_argument("--overhead", type=float, default=0.0, help="extra USD/hour (EBS, Elastic IP, ...)")
    ap.add_argument("--raw", default=os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "results", "raw"))
    ap.add_argument("--markdown", action="store_true", help="print a Markdown table (for results/results.md)")
    ap.add_argument("--json", action="store_true", help="print JSON")
    a = ap.parse_args()

    price_h = a.price + a.overhead
    dirs = [os.path.join(a.raw, t) for t in a.tests] if a.tests else sorted(
        os.path.dirname(p) for p in glob.glob(os.path.join(a.raw, "*", "k6-summary.json")))
    rows = [r for d in dirs for r in rows_for(d, price_h)]
    if not rows:
        sys.exit(f"no k6-summary.json found for {a.tests or 'any test'} in {os.path.normpath(a.raw)}")

    if a.json:
        print(json.dumps({"usd_per_hour": price_h, "rows": rows}, indent=2))
        return

    head = ["test", "stage", "VUs", "reqs", "err %", "p95 s", "req/s", "tok/s", "srv req/s", "srv tok/s",
            "$ / 1k req", "$ / 1M tok"]
    body = [[r["test"], r["stage"], str(r["vus"]), str(r["requests"]),
             fmt(None if r["error_rate"] is None else r["error_rate"] * 100, 2), fmt(r["p95_s"], 2),
             fmt(r["req_s"], 2), fmt(r["tok_s"], 1), fmt(r["server_req_s"], 2), fmt(r["server_tok_s"], 1),
             fmt(r["usd_per_1k_req"], 4), fmt(r["usd_per_1m_tok"], 2)] for r in rows]
    note = (f"USD/hour = {a.price} instance + {a.overhead} overhead = {price_h:.4f}; "
            f"{rows[0]['max_tokens'] or '?'} output tokens per request; GPU busy all hour at that load level")
    if a.markdown:
        print("| " + " | ".join(head) + " |")
        print("|" + "---|" * len(head))
        for b in body:
            print("| " + " | ".join(b) + " |")
        print(f"\n{note}")
    else:
        w = [max(len(h), *(len(b[i]) for b in body)) for i, h in enumerate(head)]
        print("  ".join(h.rjust(w[i]) for i, h in enumerate(head)))
        for b in body:
            print("  ".join(c.rjust(w[i]) for i, c in enumerate(b)))
        print(note)


if __name__ == "__main__":
    main()