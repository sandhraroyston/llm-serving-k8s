#!/usr/bin/env bash
# VM: delete pods left in "UnexpectedAdmissionError" after a node boot.
# Why: at boot the kubelet re-admits the pods it had before the stop. The GPU pod (vLLM) is tried before the
# NVIDIA device plugin has re-registered nvidia.com/gpu, so admission fails (phase Failed, reason
# UnexpectedAdmissionError) and its ReplicaSet creates a fresh pod. The failed pod holds nothing but stays
# listed until deleted (seen at 2 of 2 VM starts with vLLM running at the stop: Sessions 3 and 4).
#   ./scripts/boot-cleanup.sh            watch for WINDOW_S (default 600 s) after the API is up, every 15 s
#   ./scripts/boot-cleanup.sh --once     one pass now (manual use)
# Installed as a systemd service that runs after k3s at every boot: ./scripts/setup-node.sh boot-cleanup
# Only Failed pods with a matching reason AND an owner (ReplicaSet/Job...) are deleted: their controller has
# already replaced them, so nothing is lost.
set -euo pipefail

REASONS="${REASONS:-^(UnexpectedAdmissionError)$}"   # regex on .status.reason
WINDOW_S="${WINDOW_S:-600}"
INTERVAL_S="${INTERVAL_S:-15}"
if [[ -z "${KUBECONFIG:-}" ]]; then
  if [[ -r /etc/rancher/k3s/k3s.yaml ]]; then export KUBECONFIG=/etc/rancher/k3s/k3s.yaml
  else export KUBECONFIG="$HOME/.kube/config"; fi
fi
command -v jq >/dev/null || { echo "jq missing" >&2; exit 1; }
ts() { date -u +%H:%M:%SZ; }

DELETED=0
pass() {  # one pass: print + delete matching pods; sets DELETED to how many were deleted
  local list n=0 ns name reason
  list=$(kubectl get pods -A --field-selector=status.phase=Failed -o json 2>/dev/null |
    jq -r --arg re "$REASONS" '.items[]
      | select((.status.reason // "") | test($re))
      | select((.metadata.ownerReferences // []) | length > 0)
      | [.metadata.namespace, .metadata.name, .status.reason] | @tsv') || return 1
  while IFS=$'\t' read -r ns name reason; do
    [[ -n "$name" ]] || continue
    echo "[$(ts)] delete $ns/$name ($reason)"
    kubectl -n "$ns" delete pod "$name" --wait=false >/dev/null && n=$((n + 1))
  done <<<"$list"
  DELETED=$n
}

if [[ "${1:-}" == "--once" ]]; then
  pass || { echo "Kubernetes API not reachable" >&2; exit 1; }
  echo "[$(ts)] deleted ${DELETED} pod(s)"
  exit 0
fi
[[ $# -eq 0 ]] || { echo "usage: $0 [--once]" >&2; exit 2; }

# Wait for the API server (k3s needs ~10-30 s after boot), up to 5 min.
for _ in $(seq 1 60); do kubectl get --raw /readyz >/dev/null 2>&1 && break; sleep 5; done
kubectl get --raw /readyz >/dev/null 2>&1 || { echo "[$(ts)] API not ready after 5 min, giving up" >&2; exit 1; }
echo "[$(ts)] API ready; watching for ${REASONS} pods for ${WINDOW_S}s"

total=0 end=$(( $(date +%s) + WINDOW_S ))
while (( $(date +%s) < end )); do
  if pass; then total=$(( total + DELETED )); fi
  sleep "$INTERVAL_S"
done
echo "[$(ts)] done: deleted ${total} pod(s)"