# Phase 6 test plan: make it faster (v1.1)

Every change is compared with the same model, GPU and k6 requests as v1.0 (`docs/test-plan.md`, results in
`results/results.md`). Each test ends with one before/after number and one sentence explaining it. Changes that don't
help are reported too.

**Setup:** 1 × T4, Llama 3.1 8B AWQ, vLLM v0.26.0, 64 output tokens, temperature 0, a new connection per request.
Configurations are values overlays (`charts/vllm/values-<name>.yaml`), switched with `scripts/overlay.sh on <name>`.
vLLM restarts on every switch, so `VLLMTargetDown` fires in between: expected.

**Reference (v1.0, T3):**

| Users | 1 | 10 | 20 | 64 |
|---|---|---|---|---|
| requests/s | 0.71 | 5.12 | 8.08 | 13.03 |
| p95 (s) | 1.43 | 1.96 | 2.47 | 4.99 |

## Tests

| ID | Configuration | Command | Compare with | Question |
|---|---|---|---|---|
| P1 | baseline | `make test NAME=p6-base PROFILE=ramp ARGS='RAMP_VUS=1,10,20,64'` | T3 | Same as v1.0 with the GPU exporter running? What limits the T4 at 1 and at 64 users? |
| P2 | `noasync` | `make test NAME=p6-noasync PROFILE=ramp ARGS='RAMP_VUS=1,10,20'` | P1 | What does async scheduling bring? (Needed to judge P3.) |
| P3 | `specdec-ngram` | `make test NAME=p6-ngram PROFILE=ramp ARGS='RAMP_VUS=1,10,20'` | P2, P1 | Does n-gram speculation help on short chats? |
| P4 | `specdec-eagle3` | `make test NAME=p6-eagle3 PROFILE=ramp ARGS='RAMP_VUS=1,10,20'` | P1 | Does EAGLE3 help with the AWQ model, and up to how many users? |
| P5 | `sched-2048` | `make test NAME=p6-mixed-2048 PROFILE=mixed` | – | Reference for mixed short and long prompts |
| P6 | `sched-512` | `make test NAME=p6-mixed-512 PROFILE=mixed` | P5 | Do smaller chunks keep running answers smooth? What do long prompts pay? |
| P7 | `sched-8192` | `make test NAME=p6-mixed-8192 PROFILE=mixed` | P5 | Do larger chunks help long prompts? |
| P8 | `specdec-ngram` | `make test NAME=p6-mixed-ngram PROFILE=mixed` (run right after P3) | P5 | n-gram when answers copy from the prompt |
| P9 | `profile` | `python3 scripts/gpu-profile.py run 1`, then `run 20` | – | Which kernels take the time? Does the GPU wait for the CPU? |

P1 to P4 run `python3 scripts/spec-smoke.py <label>` first (`baseline`, `noasync`, `specdec-ngram`, `specdec-eagle3`).

## Rules
- **P1 must be within about 5 % of the reference.** If not, find out why before going on (exporter, clock, KV cache size).
- **Smoke test decides P3 and P4:** answers garbled or mostly different from the baseline → no load test, write down why.
  Slower than the baseline on chat (speed < 1.0) → still run it, but with `STAGE_SECONDS=60` added to ARGS.
- An overlay that doesn't start (`overlay.sh` exit code 1) is a result: keep the log, go on with the next one.
- Short of time: skip P7 first, then P8.
- No load-test numbers while `profile` is on. Finish with `./scripts/overlay.sh off`.

## What to read
| Where | Column | Meaning |
|---|---|---|
| `prom-summary.txt` | `ms/tok` | exact mean time per output token: the main number for P1 to P4 |
| | `dram%` | about 80 = memory bandwidth full. Expected high at 1 user |
| | `cap%`, `MHz` | share of time the 70 W limit held the clock down. Expected high at 64 users |
| | `acc%`, `t/dr` | draft tokens accepted, tokens per drafted step (P3, P4, P8) |
| k6 table | p95, req/s | reference for latency and throughput |
| k6 mixed table | `ms/tok95`, short rows | how much running answers suffer from long prompts |
| | `ttft95 ms`, long rows | how long long prompts wait for their first token |

## Caveats
- Temperature 0 and 64-token answers: speculation gains differ for sampling or long outputs.
- Mixed results (P5 to P8) are comparable with each other only, not with T3.
- P8 runs without per-request timings, so compare its latency (p50/p95 by prompt length), not `ttft`. n-gram also runs
  without async scheduling.
- The T4 is passed through to a VM: an old DCGM release note says memory-bandwidth use may read about 12 % too high.
- The KV cache size differs per configuration (recorded in each run); it was never above 9 % used in v1.0.

## What actually ran (Session 6, 2026-12-15)
Results and explanations: `results/results.md`, section 9.

| Change | Why |
|---|---|
| All runs compared with P1, not with T3 | P1 was 5–8 % below T3; the GPU exporter explains ~1 % (`p6-dcgm` vs `p6-nodcgm`), the rest is unexplained |
| P3 with `STAGE_SECONDS=60` | smoke test: n-gram slower than the baseline on chats |
| P4 also at 64 users | to show where EAGLE3 stops paying off |
| P7 skipped, `p6-mixed-eagle3` added (`specdec-eagle3`, `PROFILE=mixed`) | 2,048 tokens per step already fit a whole long prompt; EAGLE3 under mixed load was the more useful run |
| P9 also with 64 users (`gpu-profile.py run 64`) | to explain why tensor core use stays flat from 20 to 64 users |
| `p6-knee` added (baseline, `RAMP_VUS=48,56,64 STAGE_SECONDS=120`) | to check whether fewer than 64 users reach the same throughput |
