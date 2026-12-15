# llm-serving-k8s

Self-hosted LLM serving on Kubernetes: **Llama 3.1 8B Instruct (AWQ-INT4) on vLLM**, on **k3s** on one AWS
**g4dn.xlarge (NVIDIA T4, 16 GB)**. Packaged as a **Helm chart**, deployed by **Argo CD** (app-of-apps, GitOps),
autoscaled by **KEDA** on requests in flight, observed with **Prometheus/Grafana** (metrics, dashboard, alerts) and
**OpenTelemetry → Tempo** (per-request traces), load-tested with **k6** running inside the cluster, and fronted for one
test by the **llm-d Router** (Gateway API Inference Extension endpoint picker + Envoy) for request-level routing.

**Headline (one T4, 64-token answers):** **12.2 requests/s at p95 3.3 s** (40 concurrent requests, 782 generated
tokens/s) for **≈ $0.016 per 1,000 requests** (≈ $0.24 per million tokens). Full results: [`results/results.md`](results/results.md).

## Results at a glance

| Concurrent requests | 1 | 5 | 10 | 20 | **40** | 64 |
|---|---|---|---|---|---|---|
| Requests/s | 0.71 | 3.04 | 5.12 | 8.08 | **12.2** | 13.0 |
| Generated tokens/s | 45 | 195 | 328 | 517 | **782** | 834 |
| p95 latency (s) | 1.43 | 1.61 | 1.96 | 2.47 | **3.29** | 4.99 |
| Time per output token | 22 ms | 24 ms | 29 ms | 36 ms | 49 ms | 76 ms |
| $ per 1,000 requests | 0.27 | 0.062 | 0.037 | 0.024 | **0.016** | 0.015 |

3 minutes per level, 7,596 requests, 0 errors; client-side numbers from k6, server-side from vLLM's Prometheus metrics.

- **Continuous batching is the capacity:** 40 concurrent requests give 17× the single-request throughput for 2.3× the
  latency. From 40 to 64 throughput grows only 7 % while p95 grows 52 %: the GPU is saturated.
- **At high load the limit is compute, not memory size:** nothing ever queued and the KV cache stayed below 6 %; at full load the T4 runs
  at its **70 W power limit** with the clock at ~80 % of maximum. A single request spends 98 % of its time in decode.
- **Load tests that start every user at once overstate capacity:** users that start together stay in step (prompts
  processed as one batch, then pure generation) and reach 15 req/s; users that arrive gradually, like real traffic,
  reach 13 req/s with faster first tokens (p95 243 vs 461 ms) but slower tokens.
- **Autoscaling works, and on one GPU it costs throughput:** KEDA adds a second pod within 30 s and it is Ready ~150 s
  later, then removed ~2 min after the load. Both pods share the one T4 by time-slicing, so at 10 users the setup
  serves 2.4 req/s vs 5.1 for a single pod on the whole GPU. Replicas pay off with more GPUs, not on one.
- **A Kubernetes Service balances per connection, not per request:** with keep-alive clients the pod KEDA added served
  **0 of 980** requests. Through the **llm-d Router** (per-request routing on vLLM's queue/KV metrics) it served
  **248 of 910**, about half the traffic once Ready, with no errors.
- **Losing a pod under load** cost the 6 requests in flight on it (0.5 %); the replacement was Ready in ~3 min; the p95
  latency alert fired and the target-down alert correctly did not.

## Making it faster (v1.1)

Which settings speed this server up, and why? Every change was measured against the same baseline, with GPU hardware
counters (DCGM) and a profiler trace to explain the result.

**EAGLE3 speculative decoding** (a small draft model guesses tokens, the main model checks them in one step):

| Concurrent requests | 1 | 10 | 20 | 64 |
|---|---|---|---|---|
| Time per token, baseline → EAGLE3 | 23.5 → **14.5 ms** | 31.4 → **25.0 ms** | 39.8 → 42.2 ms | 77.9 → 104.3 ms |
| Speed per token | **1.62×** | **1.26×** | 0.94× | 0.75× |
| Cost of one step compared with the baseline | 1.5× | 1.9× | 2.6× | 3.2× |

- **Speculation is a low-traffic optimisation.** A step always yields ~2.4 tokens, so it pays only while the step costs
  less than 2.4×. One user leaves the GPU waiting for memory, so checking guesses is cheap; with many users the
  compute units are already busy.
- **The bottleneck moves.** Memory bandwidth use falls from 73 % (1 user) to 41 % (64), tensor core use rises from 23 %
  to 36 %, and the 70 W power limit holds the clock down at every level.
- **Smaller prefill chunks trade total time for smoothness.** When 1 in 5 prompts has ~1,500 tokens, 512 instead of 2,048
  tokens per step cuts the worst pause between tokens from ~2.4 to ~1 s. Throughput stays about the same.
- **The GPU is busy 98–99 % of the time,** so there is nothing to gain from a faster CPU side.
- **Found in the trace:** the 4-bit kernel (Marlin) works in groups of 64 tokens. At 64 users, newly arriving prompts
  overflow the group and 43 of 60 steps read the weights a second time. 48 users reach the same throughput as 64
  with 18 % lower p95.
- **What didn't help:** n-gram speculation (up to 7 % slower than its own baseline on chats, 1.8× only when answers copy
  the prompt).

These runs use their own baseline, 5–8 % below the table above. All tests, wrong predictions and limits:
[`results/results.md`, section 9](results/results.md#9-making-it-faster-phase-6-session-6-2026-12-15).

## Architecture

```mermaid
flowchart LR
  dev["Laptop<br/>(VS Code, git)"] -- push --> gh["GitHub repo"]
  gh -- pulls --> argo
  subgraph vm["AWS g4dn.xlarge · 1× T4 16 GB · k3s"]
    argo["Argo CD<br/>root app-of-apps"] --> plat["Platform apps<br/>NVIDIA device plugin · kube-prometheus-stack<br/>KEDA · OTel Collector · Tempo"]
    argo --> chart["vllm Helm chart"]
    k6["k6 Job"] -- HTTP --> svc["Service vllm:8000"]
    k6 -. T7 .-> router["llm-d Router<br/>Envoy + endpoint picker"]
    router -. per request .-> pods
    svc --> pods["vLLM pod(s)<br/>Llama 3.1 8B AWQ"]
    pods --> gpu["NVIDIA T4"]
    pods -- "/metrics" --> prom["Prometheus"]
    gpu -- hardware counters --> dcgm["DCGM exporter"] --> prom
    pods -- OTLP traces --> otel["OTel Collector"] --> tempo["Tempo"]
    prom --> keda["KEDA → HPA"] -- scales --> pods
    prom --> graf["Grafana<br/>dashboard · alerts · traces"]
    tempo --> graf
  end
```

| Component | Role |
|---|---|
| **k3s** | Lightweight Kubernetes on one VM (traefik off); `nvidia` RuntimeClass via the NVIDIA Container Toolkit |
| **NVIDIA device plugin** | Makes `nvidia.com/gpu` schedulable; time-slicing (GPU advertised as 2) for the autoscaling tests |
| **Argo CD** | GitOps: `argocd/root.yaml` → one Application per component, sync waves, ServerSideApply |
| **vLLM** (`charts/vllm`) | OpenAI-compatible server, continuous batching, Prometheus `/metrics`, OTLP traces |
| **kube-prometheus-stack** | Prometheus, Alertmanager, Grafana (dashboard + datasources loaded by sidecars) |
| **DCGM exporter** | GPU hardware counters: memory bandwidth, compute and tensor core use, power, clock |
| **KEDA** | Scales vLLM on requests in flight (running + waiting) from Prometheus |
| **OTel Collector → Tempo** | Request traces (`llm_request` span with queue/prefill/decode timings) |
| **k6** | Load generator as an in-cluster Job; results pulled from k6 and Prometheus into `results/raw/` |
| **llm-d Router** (T7 only) | Envoy + endpoint picker choosing a vLLM pod per request from its metrics |

## How it works

**GitOps from day one.** After the node is prepared (`scripts/setup-node.sh`: driver, toolkit, k3s, Argo CD), a single
`kubectl apply -f argocd/root.yaml` installs everything else from this repo. Platform charts come from their upstream
Helm repos with values from `platform/`; chart versions are pinned in `argocd/apps/*.yaml` (`scripts/pin-charts.sh`
writes them and renders every chart to catch renamed settings). A `git push` is the deploy; a `git revert` the rollback.

**The vLLM chart** (`charts/vllm`):
- `strategy: Recreate` (with one GPU a rolling update's new pod would wait forever), long startup probe.
- Model + `torch.compile` cache on a PVC: warm restarts in **122 s** instead of ~230 s cold.
- `enableServiceLinks: false`: a Service named `vllm` otherwise injects `VLLM_PORT=tcp://…`, which vLLM reads as its
  own setting and crashes.
- ServiceMonitor, 5 PrometheusRule alerts, the Grafana dashboard and the KEDA ScaledObject all ship in the
  chart and are toggled in `values.yaml`; `values-timeslice.yaml` is the overlay for the two-pods-on-one-GPU tests.
- The other `values-<name>.yaml` overlays (speculative decoding, scheduler, profiler) are switched on the running
  cluster with `scripts/overlay.sh on <name>`.

**Observability.** Prometheus scrapes vLLM every 15 s; alerts cover target down (`absent(up == 1)`, so scaling to zero
still fires), p95 latency (> 5 s, a histogram bucket edge), 5xx rate, queue saturation and restarts. vLLM emits one
OpenTelemetry span per request with queue, prefill and decode times, plus a startup trace.

**Autoscaling.** KEDA scales on `vllm:num_requests_running + vllm:num_requests_waiting`, 3 per pod. Scaling on the
queue alone oscillates: once the second pod takes requests the queue empties and the HPA removes it again. The queue
only exists when a pod's concurrency is capped (`--max-num-seqs`), otherwise vLLM batches everything.

**Load testing.** `make test NAME=<id> PROFILE=<profile>` runs k6 as a Job next to vLLM and then pulls the
server-side numbers for exactly the same window (and every load stage) from Prometheus. Every request is identical
work: 24 fixed prompts, `max_tokens 64`, `temperature 0`, and `ignore_eos` so each answer is exactly 64 tokens.
`make cost` turns throughput into $ per 1,000 requests and per million tokens.

## Design decisions

The reasoning behind the main choices, with the alternative that was considered (33 decision records, condensed).

| Area | Decision | Why | Alternative considered |
|---|---|---|---|
| Infrastructure | One AWS g4dn.xlarge (T4), On-Demand, Ubuntu 24.04, GPU stack installed by script | 4-vCPU G quota = one GPU VM; every component visible and repeatable (`setup-node.sh`); stop between sessions | local cluster + remote GPU; Deep Learning AMI / GPU Operator; Spot (interruptions mid-test) |
| Kubernetes | **k3s** on the VM (traefik off) | same Kubernetes APIs at no control-plane cost; the chart and apps carry over to EKS | EKS (~$73/month control plane), kubeadm |
| Deployment | **Argo CD app-of-apps**: one Application per component, upstream charts + values from this repo, sync waves, ServerSideApply, versions pinned by a script that also renders every chart | the cluster is rebuilt from Git with one `kubectl apply`; a push is a deploy, a revert a rollback; rendering catches renamed settings before they reach the VM | Flux, plain Helm, floating chart versions |
| Deployment | Debug a new chart with **plain Helm first**, then hand it to Argo CD | fast fix loop without commit → push → sync; the kept PVC was adopted on handover | Argo CD from the start |
| Model server | **vLLM** v0.26 | OpenAI API, continuous batching, Prometheus metrics and OTLP traces built in; runs on Turing (Triton attention, AWQ Marlin) | TGI, Triton + TensorRT-LLM, Ollama |
| Model | **Llama 3.1 8B Instruct AWQ-INT4**, `--dtype=half` | 5.4 GiB of weights leave 7.5 GiB for the KV cache on a 16 GB T4; the T4 has no bfloat16 | FP16 8B (fills the card), smaller models only |
| Chart | `Recreate` strategy, model + compile cache on a PVC, `enableServiceLinks: false`, long startup probe, small CPU request | one GPU can't run old and new pod at once; warm starts 122 s; the Service named `vllm` would inject `VLLM_PORT` and crash vLLM | RollingUpdate, emptyDir cache |
| Observability | **Prometheus** for metrics; **OTel Collector → Tempo** for traces; dashboard + alerts shipped in the chart | Grafana shows both; the Collector keeps the trace backend swappable; dashboards and rules reviewed in Git | vLLM straight to Tempo, Jaeger, dashboards built in the UI |
| Observability | Tracing on by default (one `llm_request` span per request), detailed model traces off; OTel packages from the vLLM image | per-request queue/prefill/decode breakdown at no measurable cost; no custom image | tracing only on demand; pip install at start |
| Alerts | Target down via `absent(up == 1)`; p95 threshold **5 s** on a histogram bucket edge; error rate on `status="5xx"` | scaling to zero removes the `up` series; inside a bucket the quantile is interpolated; vLLM reports status classes | `up == 0`, `status=~"5.."`, a 10 s placeholder |
| Autoscaling | **KEDA on requests in flight** (running + waiting, 3 per pod), scale-down after 120 s | scaling on the queue alone oscillates (the second pod drains it); the queue only exists with a per-pod cap (`--max-num-seqs`) | CPU-based HPA, queue length, KV-cache use |
| Autoscaling test | **GPU time-slicing** (one T4 advertised as 2) on a branch switched by `timeslice.sh`; per-pod KV cache pinned (`--kv-cache-memory`) | the only way to get two pods on one GPU; pinned KV makes cold and warm starts identical | a second GPU VM (over quota), MIG (not on T4) |
| Routing | **llm-d Router standalone** (endpoint picker + Envoy, no Gateway, no CRDs) as an optional test | a Service balances per connection, so keep-alive clients never reach scaled pods; the picker routes per request on vLLM's own metrics | a full Gateway (Istio/kgateway + InferencePool), the full llm-d stack (built for GPU fleets) |
| Load testing | **k6 as an in-cluster Job**; identical requests (24 prompts, 64 tokens via `ignore_eos`, temperature 0); a new connection per request except in the routing test | no port-forward bottleneck; equal work per request makes runs and costs comparable; per-connection balancing would otherwise hide the second pod | k6 from the laptop, vLLM's benchmark script, model sampling defaults |
| GPU metrics | **DCGM exporter** with 17 hand-picked fields, shown in the vLLM dashboard | latency and its hardware cause on one time axis; these profiling fields can be read together on a T4 | nvidia-smi (no memory bandwidth), GPU Operator |
| Performance tests | **Values overlays** switched on the live Argo CD application; a short smoke test before each speculative decoding load test | one baseline, no branch per configuration; a broken setup costs minutes, not a full run | a branch per configuration, `helm upgrade` by hand |
| Profiling | vLLM's built-in **PyTorch profiler**, summarised by a script | shows time per kernel and CPU gaps without a custom image | Nsight Systems |
| Secrets | Hugging Face token and Grafana admin password created from hidden input, never in Git; Grafana uses `existingSecret` | public repo; a chart-generated password changed on every Argo CD render | Sealed Secrets / External Secrets (future work) |
| Access | UIs on NodePorts reached through one SSH tunnel; only port 22 open | fast from far away (port-forward through the API server was slow); nothing exposed publicly | kubectl port-forward, public ports, an ingress with TLS + auth |
| Operations | Boot cleanup as a systemd unit; spend guardrails (budget alerts, spend limit without forecast-based pausing); Elastic IP | removes `UnexpectedAdmissionError` leftovers after every boot; a forecast had stopped the VM mid-session | a cluster-wide pod-GC threshold (would delete finished k6 pods), manual cleanup |
| Test scope | One session of tests; the time-sliced part kept short but with failure and routing tests | a second time-sliced pod adds no capacity on one GPU; failure and routing behaviour were new results | the full 4-stage autoscaling ramp, or no time-sliced tests |

## Why an 8B model fits on one T4

| GPU memory (vLLM at 90 %) | Size |
|---|---|
| Weights, AWQ INT4 (FP16 would be ~16 GB, the whole card) | 5.39 GiB |
| Peak activation + CUDA graphs | ~0.8 GiB |
| **KV cache** (128 KiB per token: 2 × 32 layers × 8 KV heads × 128 × 2 bytes) | **7.47 GiB = 61,200 tokens** |

That is ~15 requests at the full 4,096-token context, or hundreds of short chat requests: memory size is
never the limit for this workload. The T4 has no bfloat16 (`--dtype=half`) and no FlashAttention 2; vLLM picks the Triton attention backend
and runs the AWQ weights on the Marlin kernel by itself.

## Start times

| Start | Pod created → Ready |
|---|---|
| Cold (empty model cache, 48 s download) | ≈ 230 s |
| Warm, model cache only | 174 s |
| **Warm, model + compile cache** | **122 s** |
| After a VM boot (weights read from disk) | 186 s |
| Second pod added by KEDA, next to a busy GPU | ~150 s |

## Screenshots

| | |
|---|---|
| ![Grafana dashboard](results/screenshots/grafana-dashboard.png) Grafana "vLLM Inference" dashboard | ![Scaling timeline](results/screenshots/scaling-timeline.png) KEDA 1 → 2 → 1 replicas under load |
| ![Two vLLM processes on one T4](results/screenshots/nvidia-smi-timeslice.png) Two vLLM pods time-sliced on one T4 (100 %, 68 W) | ![Request trace](results/screenshots/tempo-trace-fast.png) One request in Tempo: queue, prefill, decode |
| ![Alert firing](results/screenshots/alert-firing.png) VLLMTargetDown firing during the alert test | ![Argo CD](results/screenshots/argocd-apps.png) Argo CD applications |
| ![GPU counters](results/screenshots/grafana-gpu-row.png) GPU counters at 1, 10 and 20 users: memory bandwidth falls as users are added (cost spikes = almost no tokens at that moment) | |

## Reproduce

Step-by-step guide: [`docs/setup.md`](docs/setup.md). In short:

1. AWS: a g4dn.xlarge (Ubuntu 24.04, 80 GB gp3) in a region with G-instance quota; SSH only from your IP.
2. On the VM: `./scripts/setup-node.sh drivers` (reboot) → `cluster` → `argocd` → `access` → `boot-cleanup`, then
   `kubectl apply -f argocd/root.yaml`.
3. `./scripts/create-secrets.sh` (Hugging Face token for the gated model, Grafana admin password; never in Git).
4. Laptop: `make tunnel` → Argo CD https://localhost:8080, Grafana http://localhost:3000, Prometheus http://localhost:9090.
5. Tests: `docs/test-plan.md` (`make test NAME=t3-ramp PROFILE=ramp`, `./scripts/timeslice.sh on|off`,
   `./scripts/t7-router.sh on|off`) and `docs/test-plan-phase6.md` (`./scripts/overlay.sh on specdec-eagle3`).

## Repo layout

| Path | Contents |
|---|---|
| `charts/vllm/` | Helm chart: deployment, service, PVC, ServiceMonitor, alerts, KEDA ScaledObject, dashboard; `values-*.yaml` overlays |
| `platform/` | Values for the platform charts (device plugin incl. time-slicing, kube-prometheus-stack, KEDA, OTel Collector, Tempo, DCGM exporter, llm-d Router for T7) |
| `argocd/` | `root.yaml` (app-of-apps) + one Application per component |
| `loadtest/` | k6 script (profiles, per-stage tags), prompts, Job, `run.sh` |
| `scripts/` | node setup, secrets, chart pinning, tunnel, results collection, cost, observability checks, time-slicing and overlay switches, router test, speculation smoke test, GPU profiling, boot cleanup |
| `results/` | `results.md`, raw data per test (`raw/<id>/`), screenshots |
| `docs/` | test plans, setup guide |

## Stack and versions

| Component | Chart / package | Version |
|---|---|---|
| vLLM | vllm/vllm-openai | v0.26.0 (V1 engine, Triton attention, AWQ Marlin) |
| Model | hugging-quants/Meta-Llama-3.1-8B-Instruct-AWQ-INT4 | – |
| k3s | get.k3s.io (stable) | v1.37.3+k3s1 (containerd 2.3.7) |
| Argo CD | install.yaml (stable) | v3.6.6 |
| NVIDIA driver / Container Toolkit | nvidia-driver-620-server / nvidia-container-toolkit | 620.70.06 (CUDA 13.5) / 1.20.2 |
| NVIDIA device plugin | nvdp/nvidia-device-plugin | 0.20.2 |
| kube-prometheus-stack | prometheus-community/kube-prometheus-stack | 96.2.1 |
| KEDA | kedacore/keda | 2.21.1 |
| OpenTelemetry Collector | open-telemetry/opentelemetry-collector | 0.184.3 (Collector 0.166.0) |
| Tempo | grafana-community/tempo | 3.2.2 |
| NVIDIA DCGM exporter | dcgm-exporter (nvidia.github.io) | 4.10.0 (DCGM 4.8.0) |
| llm-d Router (T7) | oci://ghcr.io/llm-d/charts/llm-d-router-standalone | v1.1.0 |
| k6 | grafana/k6 | 2.4.0 |
| Helm | get-helm-3 | v3.22.2 |

Infrastructure: AWS g4dn.xlarge (1× T4 16 GB, 4 vCPU, 16 GB RAM), Ubuntu 24.04.5 (kernel 7.0 AWS), ap-southeast-2.
Compute used for the whole project: ≈ 11 VM hours over 6 sessions (≈ $7.50 at $0.684/h), the VM stopped between sessions.

## Gotchas worth knowing

- **A Service named `vllm` crashes vLLM** through injected `VLLM_PORT=tcp://…`: set `enableServiceLinks: false`.
- **Kubernetes Services balance per TCP connection.** Keep-alive clients never reach a newly scaled pod; use
  request-level routing (Envoy, a mesh, or the Gateway API Inference Extension / llm-d Router).
- **KEDA on queue length alone oscillates** once the extra pod drains the queue; scale on requests in flight.
- **Load tests that start all users at once** synchronise them and overstate saturation throughput (15 vs 13 req/s).
- **vLLM's latency histograms are coarse** (…, 2.5, 5, 10 s): server-side p95 can read 4.85 s when clients see 2.60 s.
  Use client percentiles; put alert thresholds on bucket edges.
- **vLLM applies the model's `generation_config.json`** (Llama 3.1: temperature 0.6) when a request sets none; set
  sampling explicitly in benchmarks.
- **Small `--gpu-memory-utilization` + cold compile** can leave too little KV cache (memory profiling counts the
  compile's temporary memory); `--kv-cache-memory=<bytes>` pins it and skips profiling.
- **GPU time-slicing shares a GPU without isolating it**: processes take turns, two vLLM pods were slower than one;
  a replacement pod waits for the terminating pod's GPU slot.
- **A deleted vLLM pod drops its in-flight requests**: zero-error rollouts need a graceful shutdown or client retries.
- **After a node reboot** a GPU pod can end up in `UnexpectedAdmissionError` (re-admitted before the device plugin is
  back); `scripts/boot-cleanup.sh` deletes those after every boot.
- **Argo CD + charts that generate random secrets** (Grafana admin password) create a new value on every render;
  supply your own Secret (`existingSecret`).
- **App-of-apps with selfHeal:** to pause one child app, turn off auto-sync on the root app too.
- **Speculative decoding can slow a busy server down:** test it at your real concurrency, not with one request.
- **n-gram speculation switches off async scheduling in vLLM v0.26:** compare it with a baseline that has it off too.
- **A p95 can hide long freezes:** rare multi-second pauses between tokens only showed at p99.
- **Helm parses `{{ }}` inside YAML comments** in templates.
- **Read upstream chart resource defaults** before installing on a small node (the llm-d Router chart requests
  12 CPUs and 16 GiB by default).

## Limitations and future work

- **One GPU:** the autoscaling tests prove the mechanism, not added capacity. On a real cluster the same ScaledObject
  is the pod layer; node autoscaling (Cluster Autoscaler / Karpenter, one replica per GPU), warm replicas and
  request-level routing complete it.
- **Graceful shutdown** (preStop delay + termination grace period) for zero-error scale-down and rollouts.
- **Performance:** a newer GPU (FP8, FlashAttention 2), SGLang as a second engine, EAGLE3 switched on only at low load.
- Secrets via Sealed Secrets / External Secrets; CI (helm lint + render) on pull requests; multi-GPU topics (tensor
  parallelism, llm-d prefill/decode disaggregation) need more than one T4.

## Documentation

- [`results/results.md`](results/results.md): all measured numbers, per test, with caveats
- [`docs/test-plan.md`](docs/test-plan.md): tests T1–T7, commands, expected results
- [`docs/test-plan-phase6.md`](docs/test-plan-phase6.md): tests P1–P9 (v1.1)
- [`docs/setup.md`](docs/setup.md): reproduce the cluster from zero
