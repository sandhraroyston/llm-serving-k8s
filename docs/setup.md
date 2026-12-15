# Setup: rebuild the cluster from zero

A clean, tested order for reproducing this project on one AWS GPU VM. Everything after the node preparation comes
from Git through Argo CD. Times are from the original build; total ≈ 1 h of VM time to a serving model.

## 0. What you need

| Item | Notes |
|---|---|
| AWS account with **G-instance quota** | "Running On-Demand G and VT instances" ≥ 4 vCPU in your region (default is 0: request it in Service Quotas first; quota, key pair and security group are per region) |
| Budget guardrails | a cost budget with alerts (exclude credits so it tracks gross spend). If your account has an AWS **spend limit**, turn its early controls off for GPU work: they pause instances on a *forecast* |
| Hugging Face | account, accepted Llama 3.1 licence, a **read** token |
| Laptop | git, SSH (WSL or Linux/macOS), optional: Helm + jq + make for `make lint`, VS Code Remote-SSH |
| Your fork of this repo | public (Argo CD pulls it without credentials) |

**Point Argo CD at your fork.** All Application files reference this repo; replace the owner once and commit:
```bash
grep -rl 'github.com/sandhraroyston/llm-serving-k8s' argocd/ | xargs sed -i 's#github.com/sandhraroyston/#github.com/<you>/#'
git commit -am "Argo CD: point to my fork" && git push
```

## 1. Launch the VM (AWS console)

| Field | Value |
|---|---|
| AMI | Ubuntu Server 24.04 LTS (HVM, SSD), x86_64 |
| Instance type | g4dn.xlarge (1× T4 16 GB, 4 vCPU, 16 GB RAM), On-Demand |
| Storage | **80 GiB gp3** root volume (the instance-store NVMe is wiped on every stop: not used) |
| Security group | inbound **22/tcp from your IP only**; no other ports (UIs go through an SSH tunnel) |
| Optional | an Elastic IP, so the address survives stop/start (~$0.005/h, also while stopped; release it at teardown) |

Laptop `~/.ssh/config`:
```
Host llm-gpu
    HostName <public IP or Elastic IP>
    User ubuntu
    IdentityFile ~/.ssh/<key>.pem
    ServerAliveInterval 60
```
(Windows OpenSSH / VS Code refuses keys readable by other users: `icacls <key> /inheritance:r` and grant only yourself.)

## 2. Prepare the node (VM, ~25 min)

```bash
ssh llm-gpu
git clone https://github.com/<you>/llm-serving-k8s.git && cd llm-serving-k8s
sudo sed -i "s/^#\?\$nrconf{restart} = .*/\$nrconf{restart} = 'a';/" /etc/needrestart/needrestart.conf   # no restart prompts
./scripts/setup-node.sh drivers      # apt upgrade, headers, NVIDIA -server driver (~10 min)
sudo reboot
```
Reconnect, then:
```bash
cd ~/llm-serving-k8s
nvidia-smi                           # Tesla T4, 15360 MiB
./scripts/setup-node.sh cluster      # NVIDIA Container Toolkit, k3s (traefik off), kubeconfig, node label, Helm
source ~/.bashrc
kubectl get nodes; kubectl get runtimeclass   # Ready; nvidia
./scripts/setup-node.sh argocd       # Argo CD + Application health check; prints the admin password
./scripts/setup-node.sh access       # Argo CD UI on NodePort 30443; prints the node's private IP
./scripts/setup-node.sh boot-cleanup # systemd unit that removes UnexpectedAdmissionError GPU pods after each boot
sudo apt-get install -y make jq
```
Every stage is safe to re-run. The toolkit must be installed **before** k3s (the `cluster` stage does it in that order),
otherwise k3s doesn't register the `nvidia` runtime (`sudo systemctl restart k3s` fixes it).

## 3. Secrets (VM, before the apps start)

```bash
./scripts/create-secrets.sh          # hidden input: Hugging Face token (Secret hf-token in llm),
                                     # Grafana admin password ≥ 12 chars (Secret grafana-admin in monitoring)
```
Values are piped to kubectl and never written to disk or Git. Existing Secrets are kept (`FORCE=1` replaces).

## 4. Install everything from Git (VM, ~10 min + model download)

```bash
kubectl apply -f argocd/root.yaml
kubectl get applications -n argocd -w     # 8 apps → Synced / Healthy
```
Sync waves: device plugin, kube-prometheus-stack, KEDA → OTel Collector, Tempo, grafana-extras → vLLM. The first vLLM
start pulls the 8.9 GB image (~4 min) and downloads the model (~50 s) into the cache PVC; later starts take ~2 min.

Checks:
```bash
kubectl describe node | grep -E '^\s+nvidia.com/gpu'   # 1
./scripts/obs-check.sh status      # apps, chart version, scrape target up, 5 alert rules, dashboard ConfigMap
./scripts/obs-check.sh startup     # start time, KV-cache size (~61,200 tokens at gpu-mem 0.90)
./scripts/obs-check.sh traffic 10 1   # 10 chat requests, all 200
```

## 5. Open the UIs (laptop)

```bash
NODE_IP=<private IP from step 2> make tunnel    # or ./scripts/tunnel.sh llm-gpu
```
Argo CD https://localhost:8080 (admin / printed password) · Grafana http://localhost:3000 (admin / your password,
dashboard "vLLM Inference") · Prometheus http://localhost:9090. Traces: Grafana → Explore → Tempo,
`{name="llm_request"}`.

## 6. Run the tests

Follow `docs/test-plan.md`. The building blocks:
```bash
make test NAME=t2-baseline PROFILE=baseline          # k6 Job + Prometheus export → results/raw/t2-baseline/
make test NAME=t3-ramp PROFILE=ramp                   # 1/5/10/20/40/64 users × 180 s
./scripts/timeslice.sh on                             # GPU advertised as 2, smaller vLLM pods, KEDA on
make test NAME=t4-ramp PROFILE=ramp ARGS='RAMP_VUS=1,10 STAGE_SECONDS=360'
./scripts/t7-router.sh on                             # llm-d Router (optional request-level routing test)
./scripts/t7-router.sh off; ./scripts/timeslice.sh off
make cost-md TESTS='t2-baseline t3-ramp'              # $ per 1k requests / 1M tokens
```
Before load tests, close VS Code Remote (it uses VM CPU/RAM) and use plain SSH.

## 7. Every session: start and end routine

**Start**
1. Console: start the instance (check the spend limit is not paused).
2. `ssh llm-gpu`, then:
   ```bash
   cd ~/llm-serving-k8s && git pull --ff-only && git log --oneline -1   # stop here if the pull fails
   kubectl get pods -A | grep -vE 'Running|Completed'                   # nothing (boot cleanup handles leftovers)
   kubectl get applications -n argocd                                   # all Synced / Healthy
   ```
3. Laptop: `make tunnel`.

**End**
1. Copy results to the laptop **before** stopping (Prometheus and Tempo keep no history across a stop):
   ```bash
   ssh llm-gpu 'cd ~/llm-serving-k8s/results/raw && tar czf - <test dirs>' | tar xzf - -C results/raw
   git add results && git commit -m "results" && git push
   ```
2. VM: move the copied result folders out of the repo (`mv results/raw/<test dirs> ~/old-results/`), or the next
   `git pull` refuses to overwrite them.
3. Console: **Stop** the instance and check it shows *Stopped*. Stopping keeps the disk (OS, k3s, images, model cache).

## 8. Teardown

Console: **Terminate** the instance → check EC2 → Volumes (none left) → **release the Elastic IP** → check billing the
next day. Delete the Hugging Face token if it was created only for this.

## Cost

g4dn.xlarge ≈ $0.684/h On-Demand (ap-southeast-2); 80 GB gp3 ≈ $0.25/day while stopped; Elastic IP ≈ $0.12/day. The
original build used ≈ 8 VM hours over five sessions (≈ $5.50 of compute).

## Troubleshooting

| Symptom | Fix |
|---|---|
| `nvidia-smi` missing after reboot | `sudo apt install -y linux-headers-$(uname -r)`, rerun `setup-node.sh drivers`, reboot |
| No `nvidia` RuntimeClass | toolkit installed after k3s → `sudo systemctl restart k3s` |
| vLLM `CrashLoopBackOff`, `get_open_port()` in the log | Service links inject `VLLM_PORT`; the chart sets `enableServiceLinks: false` (keep it) |
| vLLM 401/403 on download | Hugging Face token wrong or licence not accepted → `FORCE=1 ./scripts/create-secrets.sh hf` |
| Pod Pending "Insufficient nvidia.com/gpu" | device plugin not ready yet, or another pod holds the GPU (old smoke/test pods) |
| Pod `UnexpectedAdmissionError` after a boot | harmless leftover; `scripts/boot-cleanup.sh --once` (runs by itself after boot once installed) |
| Grafana `CreateContainerConfigError` | Secret `grafana-admin` missing → `./scripts/create-secrets.sh grafana` |
| Argo CD reverts a manual change | selfHeal; to pause the vllm app, turn off auto-sync on **root** and vllm |
| SSH timeout | new public IP after stop/start (update `HostName`) or your home IP changed (update the security group) |
| Instance stops by itself | AWS spend limit early controls (CloudTrail shows `AWSServiceRoleForBudgetsSpendLimitMember`) |
| `git pull` on the VM refuses ("untracked files would be overwritten") | results created on the VM were committed from the laptop; move them aside and pull |