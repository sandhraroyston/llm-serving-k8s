# Architecture decision records

Format: context → decision → alternatives → consequences.

### ADR-1 Remote only, one AWS GPU VM
- **Context:** laptop has no spare RAM/GPU; $100 AWS credits.
- **Decision:** build and test everything on one g4dn.xlarge; the laptop only edits, pushes and connects.
- **Alternatives:** local kind/minikube + remote GPU (two configs to maintain).
- **Consequences:** one environment, less config; paid hours kept low by writing files before each session and stopping the VM after.

### ADR-2 k3s on a single VM, not EKS
- **Context:** EKS control plane costs ~$73/month; one GPU node is enough.
- **Decision:** k3s (traefik disabled; UIs via port-forward).
- **Alternatives:** EKS, kubeadm, microk8s.
- **Consequences:** cheap and light; single node = no HA; same Kubernetes APIs, so the chart and apps carry over to EKS.

### ADR-3 Plain Ubuntu 22.04 AMI, GPU stack installed by hand
- **Context:** learning goal; the Deep Learning AMI hides what's installed.
- **Decision:** install the driver, container toolkit and k3s with `scripts/setup-node.sh`.
- **Alternatives:** AWS Deep Learning AMI, NVIDIA GPU Operator.
- **Consequences:** more steps, but every component is documented and repeatable.

### ADR-4 vLLM as the inference server
- **Context:** need an OpenAI-compatible API, high throughput, metrics and tracing.
- **Decision:** vLLM (continuous batching, PagedAttention, Prometheus `/metrics`, OpenTelemetry tracing).
- **Alternatives:** TGI, Triton + TensorRT-LLM, Ollama.
- **Consequences:** strong throughput and built-in observability; image is large (~10 GB).

### ADR-5 Llama 3.1 8B Instruct AWQ-INT4, `--dtype=half`
- **Context:** T4 has 16 GB and no bfloat16.
- **Decision:** `hugging-quants/Meta-Llama-3.1-8B-Instruct-AWQ-INT4` (~5.5 GB weights) in float16; Qwen2.5-1.5B for smoke tests.
- **Alternatives:** FP16 8B (too big with KV cache), smaller models only.
- **Consequences:** a real 8B model fits with room for KV cache; 4-bit quantisation costs some quality.

### ADR-6 KEDA on `vllm:num_requests_waiting`, not CPU HPA
- **Context:** an LLM server is GPU-bound; CPU doesn't show load.
- **Decision:** KEDA Prometheus trigger on queue depth.
- **Alternatives:** CPU/memory HPA, custom metrics adapter.
- **Consequences:** scales on the signal users feel (waiting requests); depends on Prometheus being up.

### ADR-7 Prometheus for metrics, OTel Collector → Tempo for traces
- **Context:** vLLM exposes Prometheus metrics natively and emits OTLP traces.
- **Decision:** Prometheus scrapes metrics; vLLM sends traces to the OTel Collector, which forwards them to Tempo; Grafana shows both.
- **Alternatives:** vLLM straight to Tempo (one less hop); Jaeger; metrics via OTel too.
- **Consequences:** the Collector keeps the trace backend swappable and is where batching/sampling would live; ~150 MB extra RAM.

### ADR-8 Use the OpenTelemetry packages bundled in the vLLM image
- **Context:** older vLLM needed the OTel SDK/exporter installed separately; recent vLLM bundles them.
- **Decision:** no custom image and no install at container start; tracing = `--otlp-traces-endpoint` + `OTEL_SERVICE_NAME`.
- **Alternatives:** custom image with the packages; pip install at startup.
- **Consequences:** no extra startup time or image builds; re-check if the vLLM image tag changes.

### ADR-9 GPU time-slicing for the scaling test
- **Context:** one GPU = one real vLLM replica.
- **Decision:** advertise the GPU as 2 (device-plugin time-slicing) on a `timeslice` branch so KEDA can scale 1 → 2.
- **Alternatives:** a second GPU VM (over quota/budget).
- **Consequences:** proves the scaling mechanism, not extra capacity; each pod gets half the GPU memory (smaller model/context for that test).

### ADR-10 k6 as an in-cluster Job
- **Context:** a port-forward from the laptop would bottleneck and add network noise.
- **Decision:** run k6 as a Kubernetes Job hitting `vllm.llm:8000`.
- **Alternatives:** k6/locust from the laptop; vLLM's benchmark script.
- **Consequences:** realistic, repeatable runs; results copied out by `run.sh`.

### ADR-11 Secrets never in Git
- **Context:** the HF token gives access to gated models.
- **Decision:** `scripts/create-secrets.sh` creates the Secret from hidden input; `.gitignore` blocks keys and env files.
- **Alternatives:** Sealed Secrets, External Secrets + AWS Secrets Manager (future work).
- **Consequences:** the Secret must be recreated on a new cluster; not tracked by ArgoCD.

### ADR-12 ArgoCD app-of-apps, multi-source, sync waves, ServerSideApply
- **Context:** the cluster should be rebuildable from Git.
- **Decision:** `root.yaml` → one Application per component; Helm charts from upstream repos + values from this repo (`ref: values`); waves 0 (device plugin, kps, KEDA) → 1 (OTel, Tempo, grafana-extras) → 2 (vLLM); ServerSideApply for large CRDs; an Application health check in `argocd-cm` so waves wait for child apps; chart versions pinned with `scripts/pin-charts.sh`.
- **Alternatives:** Flux, plain Helm, ApplicationSets.
- **Consequences:** one `kubectl apply` installs the platform; a Git push is the deploy.

### ADR-13 Laptop-first editing + VS Code Remote-SSH
- **Context:** the VM bills per hour.
- **Decision:** write files on the laptop, push, then pull/sync on the VM; use VS Code Remote-SSH only for running and debugging.
- **Alternatives:** editing on the VM.
- **Consequences:** fewer paid hours; small fixes on the VM must be committed back.