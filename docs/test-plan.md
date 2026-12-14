# Test plan (Phase 5 / Session 5)

**Status: FINAL (2026-12-14),** after the Session 4 dry runs (8 runs: capacity curve 1–64 users, KEDA 1 → 2 → 1
four times). Session 5 only follows this list. Results go into `results/results.md` (template in the repo).

## Setup common to every test

| Item | Value |
|---|---|
| Hardware | 1 × AWS g4dn.xlarge (NVIDIA T4 16 GB, 4 vCPU, 16 GB RAM), ap-southeast-2, On-Demand $0.684/h |
| Model | `hugging-quants/Meta-Llama-3.1-8B-Instruct-AWQ-INT4`, vLLM v0.26.0, float16 (Triton attention, AWQ Marlin) |
| Load generator | k6 2.4.0 as a Job inside the cluster (`loadtest/k6-job.yaml`), target `http://vllm.llm:8000` (T7b: the router) |
| Requests | 24 fixed prompts + fixed system prompt; `max_tokens 64`, `temperature 0`, `top_p 1`, `ignore_eos: true` → every request generates exactly 64 tokens |
| Load model | closed loop: each user (VU) sends its next request when the previous one returns, no think time |
| Connections | a new TCP connection per request (`CONN_REUSE=false`, default) so the Service spreads requests over all Ready pods; T7 uses keep-alive on purpose |
| Recording | `make test NAME=<id> PROFILE=<profile> [ARGS='K=V …']` = `loadtest/run.sh` (k6 summary per stage, vLLM pods + KV-cache size, run-info) + `scripts/collect-results.sh` (Prometheus per run and per stage, time series, scaling timeline) → `results/raw/<id>/` |
| Per-pod split | `./scripts/t7-router.sh perpod <id>` → `results/raw/<id>/per-pod.txt` (requests, max running, max waiting per vLLM pod) |
| Before testing | plain SSH only (VS Code Remote closed: it uses RAM/CPU on the VM); no other traffic; `./scripts/obs-check.sh status` clean |

### Configurations

| Name | How | vLLM per pod | Replicas | KV cache |
|---|---|---|---|---|
| **main** (baseline) | root app on `main` | gpu-mem 0.90, max-model-len 4096, no concurrency cap | 1 (fixed) | ~61,200 tokens (warm-compile start; recorded per run) |
| **timeslice** | `./scripts/timeslice.sh on` (GPU advertised as 2) | gpu-mem 0.45, max-model-len 2048, `--max-num-seqs 4`, `--max-num-batched-tokens 512`, `--kv-cache-memory 1 GiB` | 1–2, KEDA on requests in flight (running + waiting), 3 per pod; scale-down after 120 s | 8,192 tokens (pinned) |

The two configurations are **not the same server**: timeslice caps each pod at 4 concurrent requests and half the
GPU memory, and the two pods take turns on the GPU (no isolation, no concurrent kernels). T4/T5 show the autoscaling
mechanism and its cost on one GPU, not extra capacity.

### Latency target and what counts as "capacity"

**p95 end-to-end ≤ 4 s for a 64-token answer** (k6, client side). Session 4: p95 3.44 s at 40 users, 4.50 s at
64 → target crossed between them (interpolated ~53 users ≈ 13.6 req/s). **Capacity of one T4 = the highest req/s of
a T3 stage with p95 ≤ 4 s and errors < 1 %.** The alert `VLLMHighP95Latency` fires at p95 > 5 s for 5 min
(server side; 5 s is a histogram bucket edge).

## Session order

| # | Test | Config | Command | Duration | Record | Expected (Session 4 direction) |
|---|---|---|---|---|---|---|
| T1 | Warm-up | main | `make test NAME=t1-warmup PROFILE=warmup` | 2 min | nothing (discard) | first requests after a boot are ~1 s slower |
| T2 | Baseline, 1 user | main | `make test NAME=t2-baseline PROFILE=baseline` | 5 min | p50/p95 e2e, TTFT p95, inter-token p50, tokens/s, KV tokens | p95 ≈ 1.5 s, ~44 tokens/s, TTFT < 0.1 s |
| T6a | Fast trace | main | during T2: Grafana → Explore → Tempo, `{name="llm_request"}` → open one | – | `tempo-trace-fast.png` (have it already from Phase 3; retake only if T2 differs) | queue ≈ 0, decode ≈ 97 % |
| T3 | Load ramp, no autoscaling | main | `make test NAME=t3-ramp PROFILE=ramp` (stages 1, 5, 10, 20, 40, 64 users × 180 s) | 18 min | per stage: p50/p95/p99, req/s, tokens/s, errors, TTFT p95, queue, KV use; Grafana screenshot at 40–64 users | throughput ~22× at 64 users; p95 crosses 4 s between 40 and 64; queue 0, KV < 10 % |
| – | switch | | `./scripts/timeslice.sh on` | 2–4 min | log in `~/obs/timeslice-on-*.log` | GPU = 2, ScaledObject READY, 1 pod |
| T4 | Ramp with KEDA + time-slicing | timeslice | `make test NAME=t4-ramp PROFILE=ramp ARGS='RAMP_VUS=1,5,10,20 STAGE_SECONDS=300'` | 20 min (+ 3 min scale-down) | replica timeline, scale-up delay (decision → 2nd pod Ready), per stage p95 + req/s vs T3, per-pod split | 1 pod at 1 user; 2 pods from the 5-user stage; Ready ~2.5 min after the decision; **less** req/s than T3 at the same users |
| T6b | Queued trace | timeslice | during T4's 20-user stage: `{name="llm_request" && span.gen_ai.latency.time_in_queue > 0.5}` | – | `tempo-trace-queued.png` | most of e2e spent in the queue |
| T5 | Failure: delete a serving pod | timeslice | `make test NAME=t5-failure PROFILE=steady ARGS='VUS=10 DURATION_S=480'`; when 2 pods are Ready (~+3 min) run the delete below and note the time | 8 min (+ 3 min) | failed requests (k6 + per-pod), time until 2 pods Ready again, alerts fired (Prometheus /alerts) | at most the ~4 requests in flight on that pod fail (0 if vLLM finishes them during its shutdown grace period); the ReplicaSet recreates the pod at once (HPA still wants 2), Ready again in ~2.5 min; `VLLMHighP95Latency` likely fires, `VLLMTargetDown` does not (the other pod stays up) |
| T7 | *Optional, time-boxed 30 min:* request-level routing | timeslice | see below | ~25 min | per-pod split with keep-alive: plain Service vs router | Service: pod 2 gets ~0 requests; router: both pods serve |
| – | switch back | | `./scripts/timeslice.sh off` | 2–3 min | log | GPU = 1, no ScaledObject, main pod Ready |

T5 delete (VM, second SSH session):
```bash
date -u +%H:%M:%S; kubectl -n llm delete pod --wait=false \
  "$(kubectl -n llm get pods -l app.kubernetes.io/instance=vllm --sort-by=.metadata.creationTimestamp -o name | tail -1)"
```

After every test: read `results/raw/<id>/k6-summary.txt` and `prom-summary.txt` before starting the next one.
After **T4, T5 and each T7 run**: wait until the deployment is back at 1 replica (KEDA scale-down ~2 min after the
load), then `make results NAME=<id>` again (the scaling timeline then includes the scale-down) and
`./scripts/t7-router.sh perpod <id>`. Every KEDA test starts from 1 pod.

### T7 (optional): keep-alive clients through a plain Service vs through the llm-d Router

Only after T1–T6, only if ≥ 30 min of the session plan are left. Config: timeslice (needs two pods). Router =
llm-d Router v1.1.0 standalone (Endpoint Picker + Envoy sidecar, `platform/llm-d-router/values-t7.yaml`, ADR-26).

| Step | Command | Expected |
|---|---|---|
| T7a Service, keep-alive | `make test NAME=t7-svc PROFILE=steady ARGS='VUS=10 DURATION_S=360 CONN_REUSE=true'` → wait for 1 pod → `make results NAME=t7-svc` + `./scripts/t7-router.sh perpod t7-svc` | KEDA scales to 2, pod 2 serves ~0 requests (Session 4 dry-burst 1–2: 0) |
| install | `./scripts/t7-router.sh on` (prints the exact k6 command incl. `MODEL`) | EPP pod 2/2 Ready, 6 test requests HTTP 200 |
| T7b Router, keep-alive | `make test NAME=t7-epp PROFILE=steady ARGS='VUS=10 DURATION_S=360 CONN_REUSE=true BASE_URL=http://t7-router-epp.llm:8081 MODEL=<model>'` → wait → `make results NAME=t7-epp` + `perpod t7-epp` + `./scripts/t7-router.sh status` | pod 2 serves a real share once Ready (Session 4 with new connections per request: 224 of 840) |
| T7c *(only if pod 2 got < 10 % in T7b)* | `./scripts/t7-router.sh on loadonly`, same k6 command with `NAME=t7-epp-load` | load-only scoring spreads more evenly (prefix-cache affinity favoured the warm pod) |
| remove | `./scripts/t7-router.sh off` | router gone, vLLM untouched |

T7 measures **where requests go**, not speed: two time-sliced pods are slower than one (Session 4: −12 %), whatever
routes the requests. Skipping T7a is fine if time is short: dry-burst-2 (Session 4) is the reference.

## Screenshots

| File | When |
|---|---|
| `grafana-dashboard-load.png` | T3, 40- or 64-user stage (latency + throughput + queue rows). T7 needs no screenshot: per-pod numbers come from `perpod` / `status` |
| `scaling-timeline-t4.png` | T4, after the scale-down ("Replicas" + "Requests running / waiting" panels) |
| `tempo-trace-queued.png` | T4, 20-user stage (T6b) |
| `alert-p95-firing.png` | T5, if `VLLMHighP95Latency` fires (Prometheus /alerts or Grafana) |

Already in `results/screenshots/`: `nvidia-smi.png`, `nvidia-smi-timeslice.png`, `argocd-apps.png`, `argocd-vllm.png`,
`grafana-dashboard*.png`, `alert-firing.png`, `tempo-trace-fast.png`, `scaling-timeline.png` (Session 4).
Save as `name.png` with "All files" selected (Windows adds a second `.png` otherwise).

## Time and cost

Start routine ~15 min · T1 + T2 ~8 min · T3 ~20 min · switch ~4 min · T4 ~25 min · T5 ~12 min · T7 ~25–35 min ·
switch back + fetch + screenshots ~15 min → **~2 h without T7, ~2.5 h with it** (≈ $1.40–1.70).
The VM is **stopped, not terminated**, at the end: Phase 6 ("make it faster") reuses it; terminate and release the
Elastic IP after Phase 6.

## Caveats to state with the results

- **k6 is the reference for end-to-end percentiles.** vLLM's latency histogram has wide buckets (…, 2.5, 5, 10 s);
  `histogram_quantile` interpolates inside them (Session 4: server p95 4.85 s vs k6 2.60 s at 20 users). Prometheus
  is used for TTFT, inter-token latency, throughput, queue, KV use and replicas.
- T4/T5 run a different server (half memory, 2048 max length, 4-request cap, pinned 8,192-token KV): compare the
  trend with T3, not the exact numbers.
- KV-cache size on main differs between cold- and warm-compile starts (54,656 vs 61,200 tokens at 0.90): recorded per
  run in `vllm-pods-before.txt`.
- Each stage includes its 10 s ramp-in; the first stage of a run also includes the warm-up of the k6 Job.
- T1–T5 open a new connection per request; real clients reuse connections, which a plain Service cannot balance
  (T7 shows it, and the fix).
- Cost per 1k requests / 1M tokens assumes the node is busy all hour at that load level (`make cost-md`), compute
  only (disk + Elastic IP ≈ $0.015/h extra).
- Prometheus has no persistent storage: everything is pulled into files right after each test, and nothing is left
  for after a VM stop.