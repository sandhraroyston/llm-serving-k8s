# Results

**Status: TEMPLATE** (filled in after Session 5). Plan and commands: `docs/test-plan.md`. Raw data per test:
`results/raw/<id>/` (`k6-summary.txt` = client side, `prom-summary.txt` = server side, `per-pod.txt`,
`scaling-timeline.txt`). Placeholders: `…`. Numbers marked *(Phase N)* were measured earlier and are only copied here.

## Setup

| Item | Value |
|---|---|
| Date / session | 2026-12-… · Session 5, VM time … h … min |
| Hardware | AWS g4dn.xlarge: NVIDIA T4 16 GB, 4 vCPU, 16 GB RAM · ap-southeast-2 · $0.684/h On-Demand |
| Software | k3s v1.37.3, vLLM v0.26.0, Llama 3.1 8B Instruct AWQ-INT4 (float16, Triton attention, AWQ Marlin), KEDA 2.21.1, k6 2.4.0 |
| Requests | 24 fixed prompts + system prompt, exactly 64 output tokens (`ignore_eos`), temperature 0 |
| Repo commit | … (from `run-info.json`) |
| KV cache (main / timeslice) | … tokens / 8,192 tokens (pinned) |

## 1. One request at a time (T2, main, 5 min)

| Metric | Value | Source |
|---|---|---|
| requests | … | k6 |
| p50 / p95 / p99 end-to-end (s) | … / … / … | k6 |
| TTFT p95 (ms) | … | Prometheus |
| inter-token latency p50 (ms) | … | Prometheus |
| generated tokens/s (whole server) | … | k6 |
| tokens/s per request (median) | … | k6 |

## 2. Capacity of one T4, one pod (T3, main, 6 stages × 180 s)

| Users | 1 | 5 | 10 | 20 | 40 | 64 |
|---|---|---|---|---|---|---|
| requests | … | … | … | … | … | … |
| req/s | … | … | … | … | … | … |
| generated tokens/s | … | … | … | … | … | … |
| p50 (s) | … | … | … | … | … | … |
| p95 (s) | … | … | … | … | … | … |
| p99 (s) | … | … | … | … | … | … |
| errors | … | … | … | … | … | … |
| TTFT p95 (ms, server) | … | … | … | … | … | … |
| max waiting (server) | … | … | … | … | … | … |
| max KV-cache use | … | … | … | … | … | … |
| $ per 1k requests | … | … | … | … | … | … |
| $ per 1M generated tokens | … | … | … | … | … | … |

*Session 4 dry run for comparison (60 s stages): req/s 0.68 / 2.80 / 4.78 / 7.58 / 12.00 / 14.93; p95 1.49 / 1.68 /
2.06 / 2.60 / 3.44 / 4.50 s.*

- **Capacity (p95 ≤ 4 s, errors < 1 %):** … req/s at … users (… generated tokens/s).
- **Batching gain:** … × the 1-user throughput at 64 users, for … × the latency.
- **Cost at that load:** $… per 1k requests, $… per 1M generated tokens (`make cost-md TESTS=t3-ramp`).
- Reading: …

## 3. Autoscaling on a time-sliced T4 (T4, timeslice, 4 stages × 300 s)

| Users | 1 | 5 | 10 | 20 |
|---|---|---|---|---|
| replicas (max available) | … | … | … | … |
| req/s | … | … | … | … |
| p95 (s) | … | … | … | … |
| errors | … | … | … | … |
| same users on main (T3) req/s / p95 | … / … | … / … | … / … | … / … |

Scaling timeline (`results/raw/t4-ramp/scaling-timeline.txt`, +s from the k6 start):

| Event | +s |
|---|---|
| desired = 2 (KEDA decision) | … |
| available = 2 (second pod Ready) | … |
| scale-up delay (decision → Ready) | … s |
| back to 1 after the load | … |

Per pod (`per-pod.txt`): pod 1 … requests, pod 2 … requests.
*Session 4 reference (10 users × 6 min, 4 runs): decision +30 s, pod 2 Ready +165–180 s, back to 1 +495 s; with
pod 2 serving: 2.49 → 2.19 req/s (−12 %), p95 4.8 → 6.9 s.*

- Reading: …

## 4. Failure: a serving pod deleted mid-load (T5, timeslice, 10 users × 8 min)

| Item | Value |
|---|---|
| pod deleted at (UTC) / +s | … / … |
| failed requests (k6) | … of … (… %) |
| replacement pod Ready after | … s |
| p95 before / during / after | … / … / … s |
| alerts fired (name, +s) | … |

- Reading: …

## 5. Where the time goes (T6, traces)

| Trace | e2e | queue | prefill | decode | TTFT |
|---|---|---|---|---|---|
| fast (main, 1 user) | … s | … ms | … ms | … s | … ms |
| queued (timeslice, 20 users) | … s | … s | … ms | … s | … s |

*Phase 3 fast trace: e2e 1.294 s = queue 0.01 ms + prefill 30 ms + decode 1.261 s, TTFT 33 ms.*
Screenshots: `tempo-trace-fast.png`, `tempo-trace-queued.png`.

## 6. Keep-alive clients: plain Service vs llm-d Router (T7, optional, timeslice, 10 users × 6 min)

| Run | Route | Connections | pod 1 requests | pod 2 requests | req/s | p95 (s) | errors |
|---|---|---|---|---|---|---|---|
| t7-svc | Service `vllm:8000` | keep-alive | … | … | … | … | … |
| t7-epp | Router `t7-router-epp:8081` (queue 2 + KV 2 + prefix 3) | keep-alive | … | … | … | … | … |
| t7-epp-load *(if run)* | Router, load-only scoring | keep-alive | … | … | … | … | … |

- Reading: …

## 7. Start times (earlier phases)

| Start | Pod created → Ready | Notes |
|---|---|---|
| cold (empty model cache) | ≈ 230 s *(Phase 2)* | download 48.5 s |
| warm, model cache only | 174 s *(Phase 2)* | torch.compile ~29 s every start |
| warm, model + compile cache | **122 s** *(Phase 3)* | torch.compile 8.8 s |
| after a VM boot (weights not in page cache) | 191 s *(Phase 4)* | model loading 50.7 s |
| timeslice pod, idle GPU, pinned KV | 91 s *(Phase 4)* | no memory profiling |
| second pod next to a busy one (KEDA) | ~150 s *(Phase 4)*, T4: … s | GPU shared while loading |

## 8. Summary for the README / resume

- One T4 serves Llama 3.1 8B AWQ at **… req/s with p95 … s** (64-token answers), **… generated tokens/s**,
  **$… per 1k requests** (≈ $… per 1M tokens).
- KEDA scales on requests in flight: decision in … s, new pod Ready in … s; on one time-sliced GPU a second pod
  costs throughput (… %), so replicas pay off only with more GPUs.
- …

## Caveats

See `docs/test-plan.md` → "Caveats to state with the results" (k6 vs Prometheus percentiles, timeslice ≠ main,
KV size per start, connection-per-request in T1–T5, cost assumption).