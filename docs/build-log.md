# Build log

Diary of every step: what/why, commands, key output, problems + fixes, time taken.
Plan: S0–S14 in 5 phases (Phase N = VM session N).

---

## 2026-12-12 · S0 · AWS, Hugging Face and laptop prep (laptop)
**What/why:** everything that doesn't need the VM, so paid hours aren't spent on setup.
- Region: **ap-southeast-2 (Sydney)** (the region where the G quota was granted)
- Quota: Running On-Demand G and VT instances = **4 vCPU** (AWS default 0) → **On-Demand**
- g4dn.xlarge price: **$____/h** (On-Demand, Linux, Sydney; ~$0.684 per third-party lists, confirm on the AWS pricing page)
- Budget: `llm-100`, $100/month, Credits + Refunds excluded, alerts 20/50/80% (actual)
- Key pair `llm-key` (RSA, .pem, Sydney) → WSL `~/.ssh` (chmod 400) + Windows `.ssh` (icacls: owner R only)
- Security group `llm-sg` (Sydney): inbound 22/TCP from <my-ip>/32 only
- Hugging Face: Llama 3.1 access approved; read token `llm-serving-k8s` (password manager only); curl test `200`
- Tools: VS Code + Remote-SSH + WSL extensions, git, gh (logged in as `sandhraroyston`)
**Problems / fixes:** didn't know which region held the quota; the Service Quotas page shows the current region in the URL (ap-southeast-2) with applied value 4.
**Time taken:** __ h

---

## 2026-12-12 · S1 · GitHub repo, skeleton, scripts, platform apps (laptop)
**What/why:** public repo that ArgoCD can pull without credentials; Session 1 only runs these files.
- Repo: https://github.com/sandhraroyston/llm-serving-k8s (public)
- Scripts: `setup-node.sh` (drivers / cluster / argocd), `create-secrets.sh`, `tunnel.sh`, `pin-charts.sh`
- ArgoCD: `root.yaml` + 6 platform apps (multi-source: chart from Helm repo + values from this repo), waves 0/1
- Chart versions pinned by `pin-charts.sh`:
  - nvidia-device-plugin ____ · kube-prometheus-stack ____ · keda ____ · opentelemetry-collector ____ · tempo ____
- All charts render with our values (`helm template`): OK / problems: ____
**Problems / fixes:** ____
**Time taken:** __ h