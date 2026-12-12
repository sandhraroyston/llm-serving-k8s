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