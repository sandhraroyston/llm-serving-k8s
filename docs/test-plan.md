# Test plan (Phase 5 / Session 5)

**Status: DRAFT (2026-12-14).** Finalised after the Session 4 dry runs (S11/S12): stage lengths, the p95 target
and the T4/T5 settings may change with what those runs show.

## Setup common to every test

| Item | Value |
|---|---|
| Hardware | 1 × AWS g4dn.xlarge (NVIDIA T4 16 GB, 4 vCPU, 16 GB RAM), ap-southeast-2, On-Demand $0.684/h |
| Model | `hugging-quants/Meta-Llama-3.1-8B-Instruct-AWQ-INT4`, vLLM v0.26.0, float16 |
| Load generator | k6 2.4.0 as a Job inside the cluster (`loadtest/k6-job.yaml`), target `http://vllm.llm:8000` |
| Requests | 24 fixed prompts (`loadtest/prompts.json`) + fixed system prompt; `max_tokens 64`, `temperature 0`, `top_p 1`, `ignore_eos: true` (exactly 64 output tokens) |
| Load model | closed loop: each VU sends its next request when the previous one returns (no think time) |
| Recording | `make test NAME=<id> PROFILE=<profile> [ARGS='K=V']` = `loadtest/run.sh` (k6 summary, per-stage table, vLLM pods + KV-cache size) + `scripts/collect-results.sh` (Prometheus per run and per stage, time series, scaling timeline), all in `results/raw/<id>/` |
| Before testing | VS Code Remote closed (plain SSH only); no other traffic; `./scripts/obs-check.sh status` clean |

Configurations:

| Name | How | vLLM | Replicas |
|---|---|---|---|
| **main** (baseline) | root app on `main` | gpu-mem 0.90, max-model-len 4096, no concurrency cap | 1 (fixed) |
| **timeslice** | `./scripts/timeslice.sh on` | gpu-mem 0.45, max-model-len 2048, `--max-num-seqs 4`, `--max-num-batched-tokens 512` | 1–2 (KEDA on `vllm:num_requests_waiting`, threshold 2) |

The two configurations are not the same server: timeslice caps each pod at 4 concurrent requests and gives it
half the GPU memory. T4 shows whether autoscaling works mechanically, not that it adds capacity.

**Latency target used to read T3:** p95 end-to-end ≤ **4 s** for a 64-token answer (about 2.5 × the
single-request time of ~1.5 s measured in Phase 3). Draft value: confirm after the S11 dry runs.

## Tests

| ID | Test | Config | Command | Duration | Record | Purpose |
|---|---|---|---|---|---|---|
| T1 | Warm-up | main | `make test NAME=t1-warmup PROFILE=warmup` | 2 min | nothing (discard) | warm caches after the start |
| T2 | Baseline | main | `make test NAME=t2-baseline PROFILE=baseline` | 5 min | p50/p95 e2e, p95 TTFT, inter-token latency, tokens/s | best-case latency (1 request at a time) |
| T3 | Load ramp, no autoscaling | main | `make test NAME=t3-ramp PROFILE=ramp` | 4 × 3 min (1→5→10→20 VUs) | per stage: p50/p95, req/s, tokens/s, errors, queue, KV-cache use | capacity of one pod; batching gain; **max req/s with errors < 1 % and p95 ≤ target** |
| — | switch | | `./scripts/timeslice.sh on` | ~4 min | switch timeline (log in `~/obs`) | |
| T4 | Ramp with KEDA + time-slicing | timeslice | `make test NAME=t4-ramp PROFILE=ramp ARGS='STAGE_SECONDS=300'` | 4 × 5 min | replica timeline, scale-up delay (queue > 0 → 2nd pod Ready), p95 and req/s vs T3 | autoscaling works; likely finding: no extra throughput from 2 pods on 1 GPU |
| T5 | Failure | timeslice | `make test NAME=t5-failure PROFILE=steady ARGS='VUS=10 DURATION_S=480'`; once both pods are Ready, `kubectl -n llm delete pod <newest vllm pod>` and note the time | 8 min | failed requests (k6), time until 2 pods Ready again, alerts fired | resilience + alerting |
| T6 | Traces | timeslice (queued) + main (fast) | during T4's 20-VU stage: Grafana → Explore → Tempo, `{name="llm_request" && span.gen_ai.latency.time_in_queue > 0.5}`; fast trace: `./scripts/obs-check.sh traffic 5 1` + `traces` on main | – | screenshots `tempo-trace-queued.png`, `tempo-trace-fast.png` | queue vs prefill vs decode time |
| — | switch back | | `./scripts/timeslice.sh off` | ~4 min | | leave main as the final state |

After every test: check `results/raw/<id>/k6-summary.txt` and `prom-summary.txt` before starting the next one.
After T4 and T5: wait until the deployment is back at 1 replica (KEDA scale-down: 120 s stabilisation), then
run `make results NAME=<id>` again so `scaling-timeline.txt` includes the scale-down.

## Screenshots

`grafana-dashboard-load.png` (T3, 20-VU stage), `scaling-timeline.png` (T4: replicas + queue panels),
`alert-*.png` (T5, if an alert fires), `tempo-trace-queued.png`, `tempo-trace-fast.png`, `nvidia-smi-timeslice.png`
(two vLLM processes on the T4).

## Results table (filled in `results/results.md`)

| Metric | T2 baseline | T3 @5 VU | T3 @10 VU | T3 @20 VU | T4 @20 VU |
|---|---|---|---|---|---|
| p50 e2e (s) | | | | | |
| p95 e2e (s) | | | | | |
| p95 TTFT (s) | | | | | |
| req/s | | | | | |
| generated tokens/s | | | | | |
| error rate | | | | | |
| replicas | 1 | 1 | 1 | 1 | |
| KV cache (tokens) | | | | | |

Plus: cold vs warm start (Phases 2–3: 230 s / 174 s / 122 s with the compile cache), scale-up delay (T4),
recovery time and failed requests (T5), cost per 1k requests and per 1M tokens (`make cost-md`).

## Caveats to state with the results

- T4/T5 use half the GPU memory per pod, max length 2048 and a 4-request cap per pod: not the same server as T3.
- Server-side numbers come from Prometheus histograms (15 s scrapes, bucket-interpolated quantiles); k6's are client-side and include HTTP; both are recorded.
- KV-cache size differs between cold- and warm-compile starts (54,656 vs 61,200 tokens at 0.90): recorded per run in `vllm-pods-before.txt`.
- Cost per 1k requests assumes the node is busy all hour at that load level.