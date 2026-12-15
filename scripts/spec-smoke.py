#!/usr/bin/env python3
"""VM: 2-minute check of a speculative decoding overlay, before spending time on full load tests. Stdlib only.

    python3 scripts/spec-smoke.py baseline         # first, with no overlay: saves the reference answers
    python3 scripts/spec-smoke.py noasync          # then once per overlay (scripts/overlay.sh on <name>)
    python3 scripts/spec-smoke.py specdec-ngram
    python3 scripts/spec-smoke.py specdec-eagle3

Sends requests one at a time (temperature 0, same request settings as k6) in two groups:
  chat = 12 of the load-test prompts (free-form answers)
  copy = 4 prompts whose answer repeats most of the input (the best case for n-gram)
Prints per group: tokens/s, ms per token, speed vs baseline, draft acceptance, and how many answers are identical to the
baseline's. Results: ~/obs/spec-smoke/<label>.json
Speculative decoding should not change greedy answers. A few can still differ, because float16 rounding changes with
the batch shape and flips near-ties; garbled text or most answers different = something is broken.
"""
import json
import os
import re
import subprocess
import sys
import time
import urllib.request

OUT = os.path.expanduser("~/obs/spec-smoke")
REPO = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..")
TEXT = ("The billing service reads orders from the queue, writes an invoice to the database, and sends a receipt by "
        "email. If the database is down, the order stays in the queue and is retried after thirty seconds. If the "
        "email provider is down, the invoice is kept and the receipt is sent later by a nightly job.")
CODE = ("def total_price(items, tax_rate):\n    total = 0\n    for item in items:\n        total += item.price * "
        "item.quantity\n    total = total + total * tax_rate\n    return round(total, 2)\n")
COPY = [
    f"Repeat this text exactly, but replace 'email' with 'SMS':\n\n{TEXT}",
    f"Correct any spelling mistakes in this text and return the full text only:\n\n{TEXT}",
    f"Rename the variable total to amount and return only the full function:\n\n{CODE}",
    f"Add a docstring to this function and return only the full function:\n\n{CODE}",
]
COUNTERS = {
    "drafts": "vllm:spec_decode_num_drafts_total",
    "draft_tokens": "vllm:spec_decode_num_draft_tokens_total",
    "accepted": "vllm:spec_decode_num_accepted_tokens_total",
    "tpot_sum": "vllm:request_time_per_output_token_seconds_sum",
    "tpot_count": "vllm:request_time_per_output_token_seconds_count",
}


def get(url):
    with urllib.request.urlopen(url, timeout=30) as r:
        return r.read().decode()


def counters(base):
    text = get(base + "/metrics")
    out = {}
    for key, name in COUNTERS.items():
        vals = re.findall(rf"^{re.escape(name)}(?:{{[^}}]*}})? (\S+)$", text, re.M)
        out[key] = sum(map(float, vals)) if vals else None
    return out


def chat(base, model, prompt, max_tokens):
    body = {"model": model, "max_tokens": max_tokens, "temperature": 0, "top_p": 1, "ignore_eos": True,
            "messages": [{"role": "system", "content": "You are a concise technical assistant."},
                         {"role": "user", "content": prompt}]}
    req = urllib.request.Request(base + "/v1/chat/completions", json.dumps(body).encode(),
                                 {"Content-Type": "application/json"})
    t0 = time.time()
    with urllib.request.urlopen(req, timeout=180) as r:
        d = json.load(r)
    return {"prompt": prompt, "seconds": time.time() - t0, "tokens": d["usage"]["completion_tokens"],
            "text": d["choices"][0]["message"]["content"]}


def run_group(base, model, prompts, max_tokens):
    before = counters(base)
    answers = [chat(base, model, p, max_tokens) for p in prompts]
    after = counters(base)
    d = {k: (after[k] or 0) - (before[k] or 0) for k in COUNTERS}
    secs = sum(a["seconds"] for a in answers)
    return {
        "answers": answers,
        "tok_s": sum(a["tokens"] for a in answers) / secs,
        "ms_per_token": d["tpot_sum"] / d["tpot_count"] * 1000 if d["tpot_count"] else None,
        "accept_rate": d["accepted"] / d["draft_tokens"] if d["draft_tokens"] else None,
        "tokens_per_draft": 1 + d["accepted"] / d["drafts"] if d["drafts"] else None,
    }


def fmt(x, spec):
    return "-" if x is None else format(x, spec)


def main():
    if len(sys.argv) != 2 or not re.fullmatch(r"[a-z0-9-]+", sys.argv[1]):
        sys.exit(__doc__)
    label = sys.argv[1]
    base = os.environ.get("BASE_URL")
    if not base:
        ip = subprocess.check_output(["kubectl", "-n", "llm", "get", "svc", "vllm", "-o",
                                      "jsonpath={.spec.clusterIP}"], text=True).strip()
        base = f"http://{ip}:8000"
    model = json.loads(get(base + "/v1/models"))["data"][0]["id"]
    with open(os.path.join(REPO, "loadtest", "prompts.json")) as f:
        prompts = json.load(f)[:12]

    for p in prompts[:2]:                       # warm-up: the first requests after a start are slower
        chat(base, model, p, 64)
    result = {"label": label, "model": model, "time": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
              "groups": {"chat": run_group(base, model, prompts, 64), "copy": run_group(base, model, COPY, 64)}}
    os.makedirs(OUT, exist_ok=True)
    with open(os.path.join(OUT, label + ".json"), "w") as f:
        json.dump(result, f, indent=2)

    ref = None
    if label != "baseline":
        try:
            with open(os.path.join(OUT, "baseline.json")) as f:
                ref = json.load(f)
        except OSError:
            print("no baseline.json yet: run 'overlay.sh off' + 'spec-smoke.py baseline' for the comparison\n")

    print(f"{label}: one request at a time, 64 tokens each, temperature 0")
    print(f"{'group':6} {'reqs':>4} {'tok/s':>7} {'ms/tok':>7} {'speed':>7} {'accept':>7} {'tok/draft':>9} {'same text':>10}")
    for name, g in result["groups"].items():
        speed = same = None
        if ref:
            r = ref["groups"][name]
            speed = g["tok_s"] / r["tok_s"]
            same = sum(a["text"] == b["text"] for a, b in zip(g["answers"], r["answers"]))
        n = len(g["answers"])
        print(f"{name:6} {n:>4} {g['tok_s']:>7.1f} {fmt(g['ms_per_token'], '.1f'):>7} "
              f"{fmt(speed, '.2f') + ('x' if speed else ''):>7} {fmt(g['accept_rate'], '.0%'):>7} "
              f"{fmt(g['tokens_per_draft'], '.2f'):>9} {f'{same}/{n}' if ref else '-':>10}")
    print("(speed = tokens/s vs baseline; accept = accepted / proposed draft tokens; tok/draft = tokens gained per step "
          "that had a draft, incl. the normal one)")
    for name, g in result["groups"].items():
        print(f"\nsample ({name}): {g['answers'][0]['text'][:200]!r}")
    print(f"\nsaved {os.path.join(OUT, label + '.json')}")


if __name__ == "__main__":
    main()