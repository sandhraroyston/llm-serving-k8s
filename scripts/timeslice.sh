#!/usr/bin/env bash
# VM: switch the cluster between the baseline (main) and the KEDA scaling test (branch `timeslice`).
#   ./scripts/timeslice.sh on       # root app -> branch timeslice: GPU advertised as 2, vLLM 0.45 + KEDA 1-2 pods
#   ./scripts/timeslice.sh off      # root app -> main: 1 GPU, vLLM 0.90, no autoscaling (baseline)
#   ./scripts/timeslice.sh status   # which branch, GPUs on the node, ScaledObject/HPA, vLLM pods + their args
# How: the `timeslice` branch differs from main only in two Application files (argocd/apps/nvidia-device-plugin.yaml
# and argocd/apps/vllm.yaml load an extra values-timeslice.yaml). The root app is applied by hand (not managed by
# Argo CD), so changing its targetRevision sticks until switched back. vLLM restarts once per switch (~2-3 min).
# Output is also appended to ~/obs/timeslice-<command>-<timestamp>.log
set -euo pipefail

CMD="${1:-status}"
NS=llm
mkdir -p "$HOME/obs"
exec > >(tee -a "$HOME/obs/timeslice-${CMD}-$(date +%Y%m%d-%H%M%S).log") 2>&1
ts() { date +%H:%M:%S; }

root_rev()  { kubectl -n argocd get application root -o jsonpath='{.spec.source.targetRevision}'; }
gpus()      { kubectl get nodes -o jsonpath='{.items[0].status.allocatable.nvidia\.com/gpu}'; }
app_state() { kubectl -n argocd get application "$1" -o jsonpath='{.status.sync.status}/{.status.health.status}' 2>/dev/null; }
refresh()   { kubectl -n argocd annotate application "$1" argocd.argoproj.io/refresh=hard --overwrite >/dev/null; }

status() {
  echo "root targetRevision: $(root_rev)   node nvidia.com/gpu allocatable: $(gpus)"
  for a in root nvidia-device-plugin vllm; do printf '  %-22s %s\n' "$a" "$(app_state "$a")"; done
  kubectl -n "$NS" get scaledobject,hpa 2>/dev/null || true
  kubectl -n "$NS" get pods -l app.kubernetes.io/instance=vllm -o wide
  echo "vllm args: $(kubectl -n "$NS" get deploy vllm -o jsonpath='{.spec.template.spec.containers[0].args}')"
  echo "deploy replicas field: $(kubectl -n "$NS" get deploy vllm -o jsonpath='{.spec.replicas}') (managed by the KEDA HPA when the ScaledObject exists)"
}

settled() {  # settled <gpus> <gpu-mem> <scaledobject yes|no>: the switch has fully rolled out
  local d
  [[ "$(gpus)" == "$1" ]] || return 1
  [[ "$(app_state nvidia-device-plugin)" == "Synced/Healthy" && "$(app_state vllm)" == "Synced/Healthy" ]] || return 1
  d=$(kubectl -n "$NS" get deploy vllm -o json) || return 1
  # new pod template rolled out (Argo CD status alone can still show the state from before the switch)
  jq -e --arg mem "--gpu-memory-utilization=$2" '
      (.spec.template.spec.containers[0].args | index($mem)) != null
      and .status.observedGeneration == .metadata.generation
      and (.status.updatedReplicas // 0) >= 1 and (.status.readyReplicas // 0) >= 1
      and (.status.unavailableReplicas // 0) == 0' <<<"$d" >/dev/null || return 1
  if [[ "$3" == yes ]]; then kubectl -n "$NS" get scaledobject vllm >/dev/null 2>&1 || return 1
  else ! kubectl -n "$NS" get scaledobject vllm >/dev/null 2>&1 || return 1; fi
}

switch() {  # switch <branch> <expected-gpus> <expected-gpu-mem> <scaledobject yes|no>
  local branch="$1" t0
  command -v jq >/dev/null || { echo "jq missing"; exit 1; }
  echo "[$(ts)] root app: $(root_rev) -> $branch"
  kubectl -n argocd patch application root --type merge -p "{\"spec\":{\"source\":{\"targetRevision\":\"$branch\"}}}" >/dev/null
  refresh root
  t0=$(date +%s)
  # root re-applies the two Application objects from the branch; refresh them so they re-render at once
  sleep 10; refresh nvidia-device-plugin; refresh vllm
  local last="" now
  while :; do
    now="gpu=$(gpus) device-plugin=$(app_state nvidia-device-plugin) vllm=$(app_state vllm) ready=$(kubectl -n "$NS" get deploy vllm -o jsonpath='{.status.readyReplicas}' 2>/dev/null || true) pods=$(kubectl -n "$NS" get pods -l app.kubernetes.io/instance=vllm --no-headers 2>/dev/null | awk '{printf "%s:%s:%s ", substr($1, length($1)-4), $2, $3}')"
    [[ "$now" != "$last" ]] && echo "[$(ts)] +$(( $(date +%s) - t0 ))s $now" && last="$now"
    settled "$2" "$3" "$4" && { echo "[$(ts)] +$(( $(date +%s) - t0 ))s settled"; break; }
    (( $(date +%s) - t0 > 900 )) && { echo "not settled after 15 min: check Argo CD and kubectl -n $NS get pods / describe"; break; }
    sleep 10
  done
  echo
  status
}

case "$CMD" in
  on)     switch timeslice 2 0.45 yes ;;
  off)    switch main 1 0.9 no ;;
  status) status ;;
  *) echo "Usage: $0 on | off | status"; exit 1 ;;
esac