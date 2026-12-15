#!/usr/bin/env python3
"""VM: record about 60 vLLM engine steps under load and show where the GPU time goes. Stdlib only.

    ./scripts/overlay.sh on profile
    python3 scripts/gpu-profile.py run 1               # 1 user
    python3 scripts/gpu-profile.py run 20              # 20 users
    ./scripts/overlay.sh off
    python3 scripts/gpu-profile.py report <trace.json.gz>    # print the table again (VM or laptop)

Writes ~/obs/profile-<users>u/: trace.json.gz (open in https://ui.perfetto.dev, the file stays in your browser),
kernels.txt (vLLM's own table) and report.txt.
If the report finds no GPU kernels, the DCGM exporter may be holding the GPU's profiling hardware: run again with
PAUSE_DCGM=1, which removes the exporter pod during the recording and brings it back afterwards.
"""
import gzip
import json
import os
import re
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.request
from collections import defaultdict

REPO = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..")
TRACE_DIR = "/tmp/vllm-profile"          # in the pod, see charts/vllm/values-profile.yaml

# First match wins. Unknown names land in "other"; the top-kernel list below the table shows the real names.
GROUPS = [
    ("matrix multiply (AWQ/Marlin, MLP + projections)", r"marlin"),
    ("KV cache write", r"reshape_and_cache|reshape_cache"),
    ("attention (Triton)", r"attention|triton"),
    ("other matrix multiply (output layer)", r"gemm|matmul|cublas"),
    ("sampling", r"sort|topk|argmax|softmax|multinomial|cumsum|scatter|gather"),
    ("memory copy", r"^memcpy|^memset|copy"),
]


def kubectl(*args, **kw):
    return subprocess.run(["kubectl", *args], check=True, capture_output=True, **kw).stdout


def post(url, body=None, timeout=600):
    req = urllib.request.Request(url, json.dumps(body).encode() if body is not None else b"",
                                 {"Content-Type": "application/json"}, method="POST")
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return r.read()


# ------------------------------------------------------------------------------------------------ report
def report(path, out=None):
    with gzip.open(path, "rt") as f:
        events = json.load(f)["traceEvents"]
    gpu = [e for e in events if e.get("ph") == "X" and e.get("cat") in ("kernel", "gpu_memcpy", "gpu_memset")]
    steps = [e for e in events if e.get("cat") == "user_annotation" and str(e.get("name", "")).startswith("execute_")]
    lines = [f"{os.path.basename(path)}: {len(events)} events, {len(gpu)} on the GPU, {len(steps)} engine steps"]
    if not any(e["cat"] == "kernel" for e in gpu):
        lines.append("NO GPU KERNELS in the trace. Try again with PAUSE_DCGM=1 (see the top of scripts/gpu-profile.py).")
    else:
        gpu.sort(key=lambda e: e["ts"])
        start, end = gpu[0]["ts"], max(e["ts"] + e["dur"] for e in gpu)
        busy, reach = 0.0, start          # time with at least one kernel running (overlaps counted once)
        for e in gpu:
            stop = e["ts"] + e["dur"]
            if stop > reach:
                busy += stop - max(e["ts"], reach)
                reach = stop
        groups, names = defaultdict(lambda: [0.0, 0]), defaultdict(lambda: [0.0, 0])
        for e in gpu:
            name = e["name"]
            group = next((g for g, rx in GROUPS if re.search(rx, name, re.I)), "other (norms, activations, rotary, ...)")
            for table, key in ((groups, group), (names, name)):
                table[key][0] += e["dur"]
                table[key][1] += 1
        total = sum(v[0] for v in groups.values())
        span = end - start
        lines.append(f"GPU span {span / 1000:.0f} ms, busy {busy / span:.1%}, waiting for the CPU {1 - busy / span:.1%}"
                     + (f"; {span / 1000 / len(steps):.1f} ms per step" if steps else ""))
        lines.append(f"\n{'share':>6} {'ms':>9} {'calls':>8}  group")
        for g, (us, n) in sorted(groups.items(), key=lambda kv: -kv[1][0]):
            lines.append(f"{us / total:>6.1%} {us / 1000:>9.1f} {n:>8}  {g}")
        lines.append(f"\n{'share':>6} {'ms':>9} {'calls':>8}  top 15 kernels by name")
        for name, (us, n) in sorted(names.items(), key=lambda kv: -kv[1][0])[:15]:
            lines.append(f"{us / total:>6.1%} {us / 1000:>9.1f} {n:>8}  {name[:110]}")
    text = "\n".join(lines)
    print(text)
    if out:
        with open(out, "w") as f:
            f.write(text + "\n")


# ------------------------------------------------------------------------------------------------ load
class Load:
    """N users, each sending the next request as soon as the last one is answered (same requests as k6)."""

    def __init__(self, base, model, users):
        with open(os.path.join(REPO, "loadtest", "prompts.json")) as f:
            self.prompts = json.load(f)
        self.base, self.model, self.stop, self.done, self.errors = base, model, False, 0, []
        self.threads = [threading.Thread(target=self.user, args=(i,), daemon=True) for i in range(users)]

    def user(self, i):
        time.sleep(i * 0.13)                 # spread the users out, so they don't run in step
        n = 0
        while not self.stop:
            body = {"model": self.model, "max_tokens": 64, "temperature": 0, "top_p": 1, "ignore_eos": True,
                    "messages": [{"role": "system", "content": "You are a concise technical assistant."},
                                 {"role": "user", "content": self.prompts[(i * 7 + n) % len(self.prompts)]}]}
            try:
                post(self.base + "/v1/chat/completions", body)
                self.done += 1
            except (urllib.error.URLError, OSError) as e:
                self.errors.append(str(e))
                time.sleep(1)
            n += 1

    def __enter__(self):
        for t in self.threads:
            t.start()
        return self

    def __exit__(self, *_):
        self.stop = True
        for t in self.threads:
            t.join(timeout=300)


# ------------------------------------------------------------------------------------------------ DCGM pause
def dcgm(pause):
    """Remove / restore the exporter pod. Its Argo CD app would undo the change, so its auto-sync is paused too."""
    auto = None if pause else {"prune": True, "selfHeal": True}
    kubectl("-n", "argocd", "patch", "application", "dcgm-exporter", "--type", "merge", "-p",
            json.dumps({"spec": {"syncPolicy": {"automated": auto}}}))
    selector = {"profiling-pause": "true"} if pause else {"profiling-pause": None}   # no node has this label
    kubectl("-n", "monitoring", "patch", "daemonset", "dcgm-exporter", "--type", "merge", "-p",
            json.dumps({"spec": {"template": {"spec": {"nodeSelector": selector}}}}))
    print("DCGM exporter " + ("paused" if pause else "restored"))
    if pause:
        for _ in range(60):
            if not kubectl("-n", "monitoring", "get", "pods", "-l", "app.kubernetes.io/name=dcgm-exporter", "-o", "name"):
                return
            time.sleep(1)
        sys.exit("the DCGM exporter pod did not stop")


# ------------------------------------------------------------------------------------------------ run
def run(users):
    dep = json.loads(kubectl("-n", "llm", "get", "deploy", "vllm", "-o", "json"))
    if not any("--profiler-config" in a for a in dep["spec"]["template"]["spec"]["containers"][0]["args"]):
        sys.exit("the profiler is not enabled: run ./scripts/overlay.sh on profile first")
    pod = kubectl("-n", "llm", "get", "pods", "-l", "app.kubernetes.io/instance=vllm", "--field-selector",
                  "status.phase=Running", "-o", "jsonpath={.items[0].metadata.name}", text=True).strip()
    ip = kubectl("-n", "llm", "get", "svc", "vllm", "-o", "jsonpath={.spec.clusterIP}", text=True).strip()
    base = os.environ.get("BASE_URL", f"http://{ip}:8000")
    with urllib.request.urlopen(base + "/v1/models", timeout=30) as r:
        model = json.load(r)["data"][0]["id"]

    def in_pod(cmd):
        return kubectl("-n", "llm", "exec", pod, "-c", "vllm", "--", "sh", "-c", cmd)

    def traces():
        return set(in_pod(f"ls {TRACE_DIR}/*.json.gz 2>/dev/null || true").decode().split())

    out = os.path.expanduser(f"~/obs/profile-{users}u")
    os.makedirs(out, exist_ok=True)
    pause = os.environ.get("PAUSE_DCGM") == "1"
    if pause:
        dcgm(True)
    try:
        before = traces()
        with Load(base, model, users) as load:
            time.sleep(10 + users * 0.13)    # let the load settle
            if not load.done:
                sys.exit(f"no request finished: {load.errors[:1]}")
            print(f"{users} user(s), {load.done} requests done; recording 60 engine steps ...")
            post(base + "/start_profile")
            time.sleep(15)                   # 60 steps take 2-5 s; tracing makes them slower
        print("load stopped; waiting for vLLM to write the trace ...")
        t0 = time.time()
        post(base + "/stop_profile")
        new = traces() - before
        for _ in range(120):
            if new:
                break
            time.sleep(1)
            new = traces() - before
        if not new:
            sys.exit(f"no trace file in {TRACE_DIR}: kubectl -n llm logs {pod} -c vllm | grep -i profil")
        name = sorted(new)[-1]
        size = -1                            # wait until the file stops growing
        while size != (now := int(in_pod(f"stat -c %s {name}"))):
            size = now
            time.sleep(2)
        print(f"trace written ({size / 1e6:.1f} MB, {time.time() - t0:.0f} s)")
        with open(os.path.join(out, "trace.json.gz"), "wb") as f:
            f.write(in_pod(f"cat {name}"))
        with open(os.path.join(out, "kernels.txt"), "wb") as f:
            f.write(in_pod(f"cat {TRACE_DIR}/profiler_out_0.txt 2>/dev/null || true"))
    finally:
        if pause:
            dcgm(False)
    print()
    report(os.path.join(out, "trace.json.gz"), os.path.join(out, "report.txt"))
    print(f"\nsaved in {out}")


if __name__ == "__main__":
    if len(sys.argv) == 3 and sys.argv[1] == "run" and re.fullmatch(r"[1-9]\d?", sys.argv[2]):
        run(int(sys.argv[2]))
    elif len(sys.argv) == 3 and sys.argv[1] == "report":
        report(sys.argv[2])
    else:
        sys.exit(__doc__)