# llm-serving-k8s

Self-hosted LLM serving on Kubernetes: **Llama 3.1 8B (AWQ) on vLLM**, running on **k3s** on a single AWS **g4dn.xlarge (NVIDIA T4)**.
Packaged as a **Helm chart**, deployed with **ArgoCD** (app-of-apps), autoscaled with **KEDA** on vLLM queue depth,
observed with **Prometheus/Grafana** (metrics + alerts) and **OpenTelemetry → Tempo** (traces), load-tested with **k6**.

> Status: work in progress. See `docs/build-log.md`.

## Architecture
Laptop (VS Code, git) → GitHub → ArgoCD on k3s → platform apps (NVIDIA device plugin, kube-prometheus-stack, KEDA,
OTel Collector, Tempo) + the vLLM chart. Diagram: `docs/architecture.png` (coming).

## Repo layout
| Path | Contents |
|---|---|
| `charts/vllm/` | Helm chart for vLLM (deployment, service, PVC, ServiceMonitor, alerts, KEDA ScaledObject, dashboard) |
| `platform/` | Helm values for the platform components |
| `argocd/` | `root.yaml` (app-of-apps) + one Application per component |
| `loadtest/` | k6 script, prompts, in-cluster Job |
| `scripts/` | Node setup, secrets, chart pinning, tunnels, results collection, cost calculation |
| `results/` | Raw test data, tables, screenshots |
| `docs/` | Build log, decisions (ADRs), setup guide, test plan |

## Results
Coming in S14: p95 latency, TTFT, tokens/s, max req/s, cost per 1k requests.

## Stack and versions
Chart versions are pinned in `argocd/apps/*.yaml` (the source of truth, updated by `scripts/pin-charts.sh`).

| Component | Chart / package | Version |
|---|---|---|
| NVIDIA device plugin | nvdp/nvidia-device-plugin | 0.20.2 |
| kube-prometheus-stack | prometheus-community/kube-prometheus-stack | 96.2.1 |
| KEDA | kedacore/keda | 2.21.1 |
| OpenTelemetry Collector | open-telemetry/opentelemetry-collector | 0.184.3 (Collector 0.166.0) |
| Tempo | grafana-community/tempo | 3.2.2 |
| k3s | get.k3s.io (stable channel) | _recorded in S4_ |
| Argo CD | install.yaml | _recorded in S5_ |
| NVIDIA driver | nvidia-driver-*-server | _recorded in S3_ |
| vLLM | vllm/vllm-openai | _recorded in S6_ |
| Model | hugging-quants/Meta-Llama-3.1-8B-Instruct-AWQ-INT4 | – |

Infrastructure: AWS g4dn.xlarge (1× T4 16 GB, 4 vCPU, 16 GB RAM), Ubuntu 22.04, ap-southeast-2.

| NVIDIA driver | nvidia-driver-620-server | 620.70.06 (CUDA 13.5) |