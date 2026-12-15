# Results

**Status: FINAL (Session 5, 2026-12-14).** Plan and commands: `docs/test-plan.md`. Raw data per test:
`results/raw/<id>/` (`k6-summary.txt` = client side, `prom-summary.txt` = server side, `per-pod.txt`,
`scaling-timeline.txt`, `prom-timeseries.json`). End-to-end latency percentiles are k6's (client side); vLLM's
server-side histograms are too coarse for them (see Caveats). Numbers marked *(Phase N)* were measured earlier.

## Setup

| Item | Value |
|---|---|
| Date / session | 2026-12-14 · Session 5, VM up 15:47 UTC (21:17 IST), tests 15:55–17:32 UTC |
| Hardware | AWS g4dn.xlarge: NVIDIA T4 16 GB (70 W), 4 vCPU, 16 GB RAM · ap-southeast-2 · $0.684/h On-Demand |
| Software | k3s v1.37.3, vLLM v0.26.0, Llama 3.1 8B Instruct AWQ-INT4 (float16, Triton attention, AWQ Marlin), KEDA 2.21.1, k6 2.4.0, llm-d Router v1.1.0 (T7) |
| Requests | 24 fixed prompts + system prompt (54 prompt tokens), exactly 64 output tokens (`ignore_eos`), temperature 0 |
| Load model | closed loop: each virtual user sends its next request when the previous answer arrives, no think time; "users" = concurrent requests |
| Repo commit | 39a342a (tests) · results ba98806 |
| KV cache (main / timeslice) | 61,200 tokens (gpu-mem 0.90, warm compile cache) / 8,192 tokens (pinned) |

## 1. One request at a time (T2, main, 5 min)

| Metric | Value | Source |
|---|---|---|
| requests / errors | 211 / 0 | k6 |
| p50 / p95 / p99 end-to-end | **1.42 / 1.43 / 1.43 s** | k6 |
| time to first token p50 / p95 | 30 / 39 ms | Prometheus |
| time per output token | ≈ 22 ms ((1.42 s − 0.03 s) / 63) | derived |
| generated tokens/s | 45.0 (one request ≈ 45 tokens/s) | k6 |
| example trace (T6a) | e2e 1.410 s = queue 0.01 ms + prefill 31 ms + **decode 1.377 s (97.7 %)**, TTFT 33 ms | Tempo |

One request spends almost all its time generating tokens, one at a time; decode of an 8B model on a T4 is limited
by reading the weights from GPU memory for every token.

## 2. Capacity of one T4, one pod (T3, main, 6 stages × 180 s)

| Users | 1 | 5 | 10 | 20 | **40** | 64 |
|---|---|---|---|---|---|---|
| requests | 127 | 548 | 921 | 1,455 | 2,199 | 2,346 |
| req/s | 0.71 | 3.04 | 5.12 | 8.08 | **12.22** | 13.03 |
| generated tokens/s | 45 | 195 | 328 | 517 | **782** | 834 |
| p50 (s) | 1.42 | 1.60 | 1.93 | 2.46 | 3.26 | 4.94 |
| p95 (s) | 1.43 | 1.61 | 1.96 | 2.47 | **3.29** | 4.99 |
| p99 (s) | 1.43 | 1.61 | 1.96 | 2.47 | 3.30 | 5.01 |
| errors | 0 | 0 | 0 | 0 | 0 | 0 |
| time to first token p95 (server) | 39 ms | 79 ms | 99 ms | 242 ms | 242 ms | 243 ms |
| time per output token (derived) | 22 ms | 24 ms | 29 ms | 36 ms | 49 ms | 76 ms |
| max waiting (server) | 0 | 0 | 0 | 0 | 0 | 0 |
| max KV-cache use | 0.2 % | 0.7 % | 1.1 % | 2.0 % | 3.9 % | 5.3 % |
| $ per 1k requests | 0.2693 | 0.0624 | 0.0371 | 0.0235 | **0.0156** | 0.0146 |
| $ per 1M generated tokens | 4.21 | 0.98 | 0.58 | 0.37 | **0.24** | 0.23 |

Extra run **t3b-64** (64 users started together, 180 s): **14.93 req/s, 956 tokens/s, p95 4.35 s**, $0.0127 / 1k,
$0.20 / 1M tokens (Session 4's 64-user run: 14.93 req/s, p95 4.50 s).

- **Capacity (p95 ≤ 4 s, errors < 1 %): 12.2 req/s at 40 concurrent requests (782 generated tokens/s), p95 3.3 s.**
- **Batching gain:** 40 concurrent requests give 17× the 1-request throughput for 2.3× the latency; 64 give 18×
  for 3.5×. From 40 to 64 throughput grows only +7 % while p95 grows +52 %: the GPU is saturated at ~13–15 req/s.
- **Cost at that load:** **$0.016 per 1,000 requests, $0.24 per 1M generated tokens** (instance price only, node busy
  all hour). One request at a time costs 17× more ($0.27 / 1k).
- **The limit is compute per decode step, not memory or scheduling:** nothing ever queued, the KV cache stayed
  ≤ 5.3 % (short chat requests use ~128 tokens of a 61,200-token cache), and the time per output token rose from
  22 ms (1 request) to 76 ms (64). Under full load the GPU ran at 100 % at its **70 W power limit with the SM clock at
  1.23–1.31 GHz (~80 % of its 1.59 GHz maximum), 52 °C** (`phase5-obs/t3b-gpu.csv`).
- **Arrival pattern matters at saturation (64 users: 13.0 vs 14.9 req/s).** In T3 users were added gradually, so
  requests were at every point of their life: the 15 s time series shows 61–64 running and a flat KV use of 5.0–5.3 %,
  i.e. almost every engine step mixed a few new prompts (prefill) into the decode batch. In t3b (and Session 4) all 64
  users started at once and stayed in step: KV use swung between 3.9 % and 8.1 % as the cohort prefilled together
  and then decoded together. Result at the same 64 running requests:

  | 64 users | gradual (T3) | together (t3b) |
  |---|---|---|
  | tokens/s | 830 | 949 |
  | time to first token p50 / p95 | 175 / 243 ms | 210 / 461 ms |
  | inter-token latency p50 (bucket) | 81 ms | 63 ms |

  Mixed prefill + decode steps make each token slower but first tokens faster; batched prefills do the reverse and
  give ~14 % more throughput. Real traffic arrives unsynchronised, so **T3's 13 req/s is the realistic saturation
  figure**; 15 req/s is an upper bound for synchronised load. (Hypothesis for the mechanism: pure-decode steps can
  use vLLM's full CUDA graphs and skip prefill work; to test in Phase 6 with the scheduler settings
  `--max-num-batched-tokens` / chunked prefill.)

## 3. Autoscaling on a time-sliced T4 (T4, timeslice, 2 stages × 360 s)

Deviation from the test plan (ADR-28): 1 → 10 users × 360 s instead of 1/5/10/20 × 300 s; the mechanism had already
been shown four times in Session 4.

| Users | 1 | 10 |
|---|---|---|
| replicas (max available) | 1 | 2 (from +540 s) |
| req/s | 0.70 | **2.37** |
| p50 / p95 / p99 (s) | 1.42 / 1.43 / 1.44 | 3.74 / **6.64** / 6.84 |
| time to first token p95 (server) | 40 ms | **4.7 s** (queue) |
| max waiting | 0 | 6 |
| errors | 0 | 0 |
| same users on main (T3) req/s / p95 | 0.71 / 1.43 s | 5.12 / 1.96 s |

Scaling timeline (`results/raw/t4-ramp/scaling-timeline.txt`, +s from the k6 start, 15 s resolution):

| Event | +s |
|---|---|
| 10-user stage starts | 360 |
| desired = 2 (KEDA decision) | **390** (≤ 30 s) |
| available = 2 (second pod Ready) | **540** (150 s after the decision) |
| load ends | 724 |
| back to 1 | **855** (131 s after the load: 120 s window + polling) |

Per pod: pod 1 891 requests, pod 2 226 (both at their limit of 4 running).

- **With one request the small pod (half the GPU memory, ≤ 4 concurrent requests) is as fast as the full one**
  (1.43 s); the cap costs nothing until there is load.
- **At 10 users the time-sliced setup delivers 54 % less than one pod on the whole GPU, at 3.4 × the p95.** Each pod
  runs at most 4 requests (up to 6 wait, TTFT p95 4.7 s), and two pods take turns on one GPU: while pod 2 serves,
  tokens come slower (inter-token p50 over the run: 34 ms when pod 2 served part of it vs 18 ms when one pod did all the work; T7).
- KEDA's chain (vLLM metrics → Prometheus → KEDA → HPA → scheduling → model load from cache → Ready → scale-down)
  works and is reproducible: decision ≤ 30 s, new pod Ready ~150 s later (model load next to a busy GPU), removal
  ~2 min after the load.
- On one GPU, capacity comes from batching inside one vLLM process; replicas add capacity only with more GPUs.

Time-slicing cost across all runs at 10 users (k6): one pod serving the whole run 2.63 req/s (T7a) · two pods serving
part of the run 2.37–2.48 req/s (T4, T5, T7b) · Session 4: 2.49 → 2.19 req/s (−12 %) once pod 2 served.

## 4. Failure: a serving pod deleted mid-load (T5, timeslice, 10 users × 8 min)

| Item | Value |
|---|---|
| pod deleted at (UTC) / +s | 17:04:36 / +248 (pod 2, the one KEDA added at +30 s, Ready at +195 s) |
| failed requests (k6) | **6 of 1,192 (0.50 %)**, all `EOF` at 17:04:36 (threshold < 1 % passed) |
| replacement pod created / Ready | at once / **+420 s, ~175 s after the delete** |
| p95 / p99 | 6.63 / **8.13 s** (T4 10-user stage: 6.64 / 6.84 s) |
| alerts | `VLLMHighP95Latency` pending 17:03:41 (load itself), **firing ≈ 17:08:41**; `VLLMTargetDown` silent |
| per pod | pod 1 1,081 · deleted pod 41 · replacement 77 |

- **The requests on the deleted pod were lost** (6 = its running + queued requests, all cut at the same second);
  vLLM stopped without finishing them. Everything else kept working on the surviving pod. Fix (future work): graceful
  shutdown (a `preStop` delay so the pod leaves the Service before SIGTERM, a grace period longer than the longest
  request) and/or client retries.
- **Recovery took ~175 s:** the ReplicaSet created the replacement immediately, but it waited **~31 s Pending for a
  GPU slot** (the terminating pod still held one of the two time-sliced slots), then loaded the model (~145 s).
- Only the tail suffered: p95 equal to T4, p99 +19 % during the ~3 min with one pod.
- **The latency alert works under real load:** it fired on the time-sliced setup (p95 > 5 s for 5 min) and stayed
  silent on the main setup at full load (server p95 4.92 s at 64 users). `VLLMTargetDown` correctly stayed silent
  because one pod stayed up.

## 5. Where the time goes (T6, traces)

| Trace | e2e | queue | prefill | decode | TTFT |
|---|---|---|---|---|---|
| fast (main, 1 user, T2) | 1.410 s | 0.01 ms | 31 ms | 1.377 s | 33 ms |
| *Phase 3 fast trace* | 1.294 s | 0.01 ms | 30 ms | 1.261 s | 33 ms |
| queued (timeslice, 10 users) | not captured; server histograms: queue p95 **4.7 s**, TTFT p95 4.7 s, e2e p95 6.6 s (k6) | | | | |

With one request at a time 98 % of the time is decode; on the capped, time-sliced setup at 10 users the waiting
time before the first token dominates the tail.

## 6. Keep-alive clients: plain Service vs llm-d Router (T7, timeslice, 10 users × 6 min)

Clients reuse their connections (`CONN_REUSE=true`), as SDKs and gateways do. KEDA timing was identical in both runs:
desired = 2 at +15 s, pod 2 Ready at +165 s, back to 1 at +480 s.

| Run | Route | pod 1 requests | **pod 2 requests** | req/s | p50 / p95 (s) | errors |
|---|---|---|---|---|---|---|
| t7-svc | Service `vllm:8000` | 980 | **0** | 2.63 | 4.00 / 4.60 | 0 |
| t7-epp | llm-d Router `t7-router-epp:8081` (queue 2 + KV 2 + prefix 3) | 662 | **248** | 2.43 | 3.44 / 6.61 | 0 |

- **A Kubernetes Service balances per TCP connection**: k6's 10 connections were opened while only pod 1 existed, so
  the pod KEDA added served nothing although it was Ready for the last ~3 min.
- **The llm-d Router picks a pod per request** (Envoy asks the Endpoint Picker, which scores the pods from vLLM's own
  metrics): pod 2 got 27 % of all requests, i.e. about half of the traffic while both pods were Ready. The router
  installed in 13 s, read vLLM v0.26's metrics unchanged and added no errors (Envoy log: all HTTP 200).
- Throughput is lower in t7-epp for the time-slicing reason above (two pods sharing a GPU), not because of the router.
- The load-only scoring variant (no prefix-cache scorer) was not needed: the default profile already spread the load.

## 7. Start times

| Start | Pod created → Ready | Notes |
|---|---|---|
| cold (empty model cache) | ≈ 230 s *(Phase 2)* | download 48.5 s |
| warm, model cache only | 174 s *(Phase 2)* | torch.compile ~29 s every start |
| warm, model + compile cache | **122 s** *(Phase 3)* | torch.compile 8.8 s |
| after a VM boot (weights not in page cache) | **186 s** (Session 5) · 191 s *(Phase 4)* | model loading 48.8 s from EBS |
| timeslice pod, idle GPU, pinned KV | **103 s** (Session 5) · 91 s *(Phase 4)* | no memory profiling |
| second pod next to a busy one (KEDA) | **150 s** (T4, T7a, T7b) · 150–165 s *(Phase 4)* | GPU shared while loading |
| replacement after a pod delete | ~175 s (T5) | incl. ~31 s waiting for the GPU slot |
| switch main → timeslice / back | 123 s (Session 5) · 224 s *(Phase 4, incl. a crash)* | GitOps, `scripts/timeslice.sh` |

## 8. Summary for the README / resume

- One T4 serves Llama 3.1 8B AWQ at **12.2 req/s with p95 3.3 s** (64-token answers, 40 concurrent requests),
  **782 generated tokens/s**, **≈ $0.016 per 1,000 requests (≈ $0.24 per 1M tokens)**; saturation ~13 req/s with
  realistic arrivals (15 req/s with synchronised ones) at the GPU's 70 W power limit.
- Continuous batching: 17× the single-request throughput at 40 concurrent requests for 2.3× the latency.
- KEDA scales on requests in flight: decision ≤ 30 s, new pod Ready in ~150 s, back down ~2 min after the load. On
  one time-sliced GPU a second pod costs throughput (−54 % vs one full-GPU pod at 10 users), so replicas pay off only
  with more GPUs (node autoscaling).
- Losing a pod under load cost 6 in-flight requests (0.5 %); recovery ~3 min; the p95 alert fired as designed.
- Keep-alive clients behind a plain Service never reached the scaled pod (0 requests); the llm-d Router (per-request
  routing on vLLM metrics) gave it ~half the load (248 requests) with no errors.

## Caveats

- **k6 is the reference for end-to-end percentiles.** vLLM's latency histograms have wide buckets (…, 1.5, 2, 2.5, 5,
  10 s); `histogram_quantile` interpolates inside them (e.g. server p95 4.88 s vs k6 3.29 s at 40 users). Prometheus
  is used for TTFT, inter-token latency (also bucketed: 0.025, 0.05, 0.075, 0.1 s…), throughput, queue, KV use and
  replicas. Server-side queue/prefill p95 of 0.285 s on main is the lowest bucket, i.e. "below 0.3 s".
- T4/T5/T7 run a different server (half memory, 2,048 max length, 4-request cap, pinned 8,192-token KV, a GPU shared
  by turns): compare the trend with T3, not the exact numbers.
- Closed-loop load: requests per second is a result of latency × users, not a set arrival rate; one "user" sends
  requests back to back, far busier than a person.
- T1–T5 open a new connection per request (so a Service spreads load); T7 uses keep-alive on purpose.
- Cost figures: instance price only ($0.684/h), node busy all hour at that load level; disk + Elastic IP add
  ≈ $0.015/h.
- No screenshots were taken in Session 5; Prometheus and Tempo keep no history across a VM stop, so the raw files in
  `results/raw/` are the record.