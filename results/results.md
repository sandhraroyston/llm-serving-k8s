# Results

**Status: FINAL (Session 5, 2026-12-14; section 9 added after Session 6, 2026-12-15).** Plan and commands: `docs/test-plan.md`. Raw data per test:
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
  use vLLM's full CUDA graphs and skip prefill work. Phase 6 found a second candidate: Marlin's groups of
  64 tokens, see section 9.6.)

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

## 9. Making it faster (Phase 6, Session 6, 2026-12-15)

Same GPU type, model and requests as above; plan: `docs/test-plan-phase6.md`, raw data: `results/raw/p6-*` and
`results/raw/phase6-obs/`. New here: DCGM hardware counters, the exact mean time per token (vLLM's sum ÷ count) and a
profiler trace.

**In one minute**

| Question | Answer |
|---|---|
| What limits the T4? | 1 user: reading the weights from memory. Many users: compute, under the 70 W power limit |
| Does EAGLE3 speculative decoding help? | **1.62× faster per token at 1 user, 1.26× at 10, slower from 20 users (0.75× at 64)** |
| Does n-gram speculation help? | Only when the answer copies the prompt (1.8×); normal chats get slower under load |
| Do smaller prefill chunks help? | Worst pause between tokens ~2.4 s → ~1 s; total time and throughput stay about the same |
| Does the GPU wait for the CPU? | No, it is busy 98–99 % of the time |

### 9.1 Baseline with GPU counters (P1, 180 s per level, 0 errors)

| Users | req/s | p95 (s) | ms per token | TTFT mean | memory bandwidth | tensor cores | clock | J per token |
|---|---|---|---|---|---|---|---|---|
| 1 | 0.67 | 1.52 | 23.5 | 29 ms | 73 % * | 23 % | 1,064 MHz | 1.63 |
| 10 | 4.72 | 2.09 | 31.4 | 91 ms | 60 % | 28 % | 1,091 MHz | 0.22 |
| 20 | 7.53 | 2.66 | 39.8 | 117 ms | 51 % | 36 % | 1,108 MHz | 0.14 |
| 64 | 12.35 | 5.25 | 77.9 | 233 ms | 41 % | 36 % | 1,161 MHz | 0.09 |

\* Steady value from the warm-up run; the 180 s average (64 %) includes idle time at the start.

- **The bottleneck moves from memory to compute** as users are added: memory bandwidth use falls, tensor core use rises.
- **The 70 W limit holds the clock down at every level,** already with 1 user (about 1.1 of 1.59 GHz).
- **Energy per token is 18× lower at 64 users than at 1.**
- All levels are 5–8 % below Session 5. The GPU exporter explains about 1 % (measured on/off: 23.35 vs 23.19 ms per
  token); the rest is unexplained, possibly a different physical T4 after the VM restart. Phase 6 therefore compares
  with this baseline, not with section 2.

### 9.2 Async scheduling (P2)

With async scheduling, vLLM prepares the next step while the GPU still works on the current one. It is on by default.

| Users | ms per token, on → off | TTFT mean, on → off |
|---|---|---|
| 1 | 23.5 → 24.3 | 29 → 30 ms |
| 10 | 31.4 → 32.5 | 91 → 64 ms |
| 20 | 39.8 → 40.7 | 117 → 79 ms |

It is worth 2–4 % per token, but costs some time to first token under load. n-gram speculation turns it off, so "off"
is the fair baseline for 9.3.

### 9.3 Speculative decoding (P3, P4)

The server guesses the next tokens cheaply and the model checks all guesses in one step. n-gram copies guesses from
earlier text; EAGLE3 uses a small trained draft model (1.9 GB).

**EAGLE3 on normal chats**

| Users | ms per token, baseline → EAGLE3 | speed per token | req/s | p95 (s) | TTFT mean | $ per 1M tokens |
|---|---|---|---|---|---|---|
| 1 | 23.5 → 14.5 | **1.62×** | 0.67 → 1.03 | 1.52 → 1.14 | 29 → 61 ms | 4.45 → 2.87 |
| 10 | 31.4 → 25.0 | **1.26×** | 4.72 → 5.59 | 2.09 → 2.04 | 91 → 184 ms | 0.63 → 0.53 |
| 20 | 39.8 → 42.2 | 0.94× | 7.53 → 6.75 | 2.66 → 3.57 | 117 → 303 ms | 0.39 → 0.44 |
| 64 | 77.9 → 104.3 | 0.75× | 12.35 → 8.83 | 5.25 → 8.72 | 233 → 742 ms | 0.24 → 0.34 |

**Why it flips:** the guesses are equally good at every level (47 % accepted, about 2.4 tokens per step). The price of
a step changes:

| Users | normal step | step with EAGLE3 | cost |
|---|---|---|---|
| 1 | 23 ms | 35 ms | 1.5× |
| 10 | 31 ms | 61 ms | 1.9× |
| 20 | 40 ms | 102 ms | 2.6× |
| 64 | 78 ms | 252 ms | 3.2× |

It pays only while a step costs less than 2.4× as much. With 1 user the GPU mostly waits for memory, so checking
guesses is cheap. With many users the extra work competes with real work, and the power limit lowers the clock further
(1,161 → 986 MHz at 64 users).

**n-gram on normal chats** (60 s per level): 24.2 / 33.9 / 43.5 ms per token at 1 / 10 / 20 users, i.e. no gain at 1
user and 4 % / 7 % slower than 9.2 "off". Only ~17 % of its guesses were accepted. When the answer repeats the prompt
(4 test prompts), it reached 1.8× with 71 % accepted.

**Do the answers change?** 16 fixed prompts, temperature 0, compared with the baseline: 1 answer differs without async
scheduling, 1 with n-gram, 3 with EAGLE3. All are different wordings of equally sensible answers. Since one also
changes without speculation, rounding in float16 is the likely reason. This is a sanity check, not a quality benchmark.

### 9.4 Long and short prompts together (P5, P6, P8)

1 in 5 requests has a ~1,535-token prompt and asks for a quote from it; the others are the normal chats.

| Configuration | 10 users: req/s, p50 / p95 (s) | 20 users: req/s, p50 / p95 (s) |
|---|---|---|
| default chunk (2048 tokens per step) | 1.67, 6.12 / 8.16 | 1.75, 11.50 / 13.37 |
| smaller chunk (512) | 1.67, 6.03 / 8.16 | 1.82, 11.12 / 14.09 |
| EAGLE3 | 1.76, 5.78 / 8.03 | 1.87, 10.69 / 14.52 |
| n-gram | 1.70, 6.28 / 9.44 | 1.90, 10.96 / 14.52 |

- **Long prompts dominate:** 10 users drop from 4.72 to 1.67 req/s. Estimated cost: ~2 s of GPU time per long prompt.
- **No configuration is a clear winner:** one run each, ~300 requests per level, and identical runs differ by up to 7 %.

**Chunk size 2048 vs 512**

| | 2048 | 512 |
|---|---|---|
| short chats, first token p95, 10 / 20 users | 3.6 / 3.6 s | **1.8 / 1.9 s** |
| short chats, total time p50, 10 / 20 users | 6.1 / 11.5 s | 6.0 / 11.1 s |
| long prompts, total time p50, 10 / 20 users | 6.2 / 11.6 s | 6.5 / 12.6 s |
| pause between tokens p99, 10 / 20 users | 1.24 / 2.20 s | **0.72 / 0.93 s** |
| pause between tokens p99.9, 10 / 20 users | 2.37 / 2.47 s | **0.95 / 0.99 s** |

With 512, a long prompt is read in pieces, so other answers continue in between. Short chats start sooner and freeze
for less time, but finish at about the same time; long prompts finish 6–9 % later. It suits chat screens where people
watch the answer appear, and brings nothing for background jobs.

### 9.5 Inside one step (P9, profiler, 60 steps each)

| Per step | 1 user | 20 users | 64 users |
|---|---|---|---|
| 4-bit model layers (Marlin) | 17 ms | 25 ms | 50 ms |
| attention (Triton) | 0.8 ms | 8.4 ms | 23 ms |
| output layer (float16) | 4.0 ms | 5.1 ms | 5.2 ms |
| **whole step** | **22.6 ms** | **39.2 ms** | **78.9 ms** |
| GPU busy | 98.2 % | 99.2 % | 99.4 % |

- **Why batching works:** one read of the weights serves all users, so 20 users cost only 1.7× the time of one.
- **What batching can't share:** every user has their own KV cache, so attention grows fastest.
- **Memory limit, checked a second way:** the output layer is 1.05 GB and takes 4.0 ms = ~263 GB/s, 82 % of the T4's
  320 GB/s.

### 9.6 Finding: above 64 tokens per step, the weights are read twice

At 64 users, 43 of the 60 profiled steps ran a second, small pass through all 4-bit layers. It cost ~18 ms each time,
about as much as a full pass for one user (17 ms), and 16 % of the GPU time.

**Cause (vLLM v0.26.0, `csrc/libtorch_stable/quantization/marlin/marlin.cu`):** Marlin processes tokens in groups of
64. 64 running answers fill a group, so the tokens of a newly arrived prompt need an extra pass.

This may also explain section 2's arrival pattern: 81 ms between tokens with mixed arrivals vs 63 ms with users in
step, a difference of 18 ms. The numbers match, but those runs were not profiled.

**Check with fewer users** (`p6-knee`, 120 s per level):

| Users | req/s | p95 (s) | ms per token |
|---|---|---|---|
| 48 | **13.20** | **3.99** | 55.5 |
| 56 | 12.59 | 4.41 | 65.0 |
| 64 | 13.26 | 4.87 | 72.3 |

48 users get the same throughput as 64 with 18 % lower p95, so a limit of about 48 concurrent requests per T4 makes
sense for this workload. The time per token rises evenly, without a jump, so this does not prove that the second pass
causes the plateau.

### 9.7 Roofline: how close to the hardware limit? (calculated)

A roofline compares the speed reached with two limits: how fast memory can deliver data and how fast the chip can
calculate. One step needs ~15 GFLOP per user and reads ~4.7 GB of weights once for everyone, so the work per byte
grows with the number of users.

| Users | FLOP per byte | memory limit | compute limit at the measured clock | reached | limited by |
|---|---|---|---|---|---|
| 1 | 3.2 | **1.0 TFLOP/s** | 44 TFLOP/s | 0.66 (65 %) | memory |
| 20 | 64 | **20 TFLOP/s** | 45 TFLOP/s | 7.7 (37 %) | memory on paper, mixed in practice |
| 64 | 204 | 65 TFLOP/s | **48 TFLOP/s** | 12.2 (26 %) | compute |

On paper the limits cross at about 47 users. The gap to the limit grows because attention, the second pass and
unpacking the 4-bit weights take time that this simple model leaves out.

### 9.8 Predictions: right and wrong

| Prediction | Result |
|---|---|
| Memory use falls and tensor core use rises with more users | right, but tensor use stays flat from 20 to 64 users (attention and second passes take a larger share) |
| The power limit matters only at high load | **wrong:** active from 1 user |
| n-gram brings little on normal chats, more when answers copy the prompt | right |
| EAGLE3: ~1.2× at 10 users, ~1.0× at 20, slower at 64 | right (1.26× / 0.94× / 0.75×) |
| Chunk 512: smoother answers for short chats | partly: the worst pauses are shorter, the mean time per token is not (63 → 82 ms at 10 users) |
| Chunk 512: long prompts wait longer | partly: they finish later, but their first token is not clearly later |
| 48 users reach the throughput of 64 with lower p95 | right |

### 9.9 Limits of these tests

- One run per configuration; two identical 64-user levels on the same day differed by 7 % (12.35 vs 13.26 req/s).
- Temperature 0 and 64-token answers; speculation can behave differently with sampling or long answers.
- DCGM averages include idle time at the start of a run, and memory use may read ~12 % high in a VM.
- n-gram also switches vLLM to an older model runner, so 9.3 does not isolate the method completely.
- Not tested: chunk size 8192 (P7, replaced by EAGLE3 under mixed load) and llama.cpp.