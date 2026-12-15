#!/usr/bin/env bash
# VM: is the DCGM exporter working, and which GPU counters does this T4 really report?
#   ./scripts/gpu-check.sh
# Reads the exporter and Prometheus through their ClusterIPs (no tunnel). Also saved to ~/obs/gpu-check-<timestamp>.log
set -euo pipefail

NS=monitoring
APP=dcgm-exporter
mkdir -p "$HOME/obs"
exec > >(tee -a "$HOME/obs/gpu-check-$(date +%Y%m%d-%H%M%S).log") 2>&1
for c in jq curl kubectl; do command -v "$c" >/dev/null || { echo "missing: $c"; exit 1; }; done
ip() { kubectl -n "$NS" get svc "$1" -o jsonpath='{.spec.clusterIP}'; }

# Every field in platform/dcgm-exporter/values.yaml
FIELDS=(
  DCGM_FI_PROF_DRAM_UTIL_RATIO DCGM_FI_PROF_SM_UTIL_RATIO DCGM_FI_PROF_SM_OCCUPANCY_RATIO
  DCGM_FI_PROF_TENSOR_UTIL_RATIO DCGM_FI_PROF_FP32_UTIL_RATIO
  DCGM_FI_DEV_GPU_UTIL_RATIO DCGM_FI_DEV_BOARD_POWER_WATTS DCGM_FI_DEV_BOARD_POWER_LIMIT_ENFORCED_WATTS
  DCGM_FI_DEV_GPU_ENERGY_JOULES_TOTAL DCGM_FI_DEV_SM_CLOCK_HERTZ DCGM_FI_DEV_SM_MAX_CLOCK_HERTZ
  DCGM_FI_DEV_MEMORY_CLOCK_HERTZ DCGM_FI_DEV_GPU_TEMP_CELSIUS DCGM_FI_DEV_FB_USED_BYTES DCGM_FI_DEV_XID_ERROR
  DCGM_FI_DEV_GPU_POWER_THROTTLE_SECONDS_TOTAL DCGM_EXP_CLOCK_EVENTS_COUNT
)

echo "==> Argo CD app and exporter pod"
kubectl -n argocd get application "$APP" -o custom-columns='NAME:.metadata.name,SYNC:.status.sync.status,HEALTH:.status.health.status'
kubectl -n "$NS" get pods -l app.kubernetes.io/name="$APP" -o wide
kubectl -n "$NS" top pod -l app.kubernetes.io/name="$APP" 2>/dev/null || true

echo; echo "==> Counters the exporter reports now (- = not reported on this GPU)"
metrics=$(curl -fsS --max-time 15 "http://$(ip "$APP"):9400/metrics") || { echo "exporter not reachable"; exit 1; }
missing=0
for f in "${FIELDS[@]}"; do
  lines=$(grep -E "^${f}[{ ]" <<<"$metrics" || true)
  if [[ -z "$lines" ]]; then printf '  %-48s -\n' "$f"; missing=$(( missing + 1 )); continue; fi
  while read -r line; do
    reason=$(sed -n 's/.*clock_event="\([^"]*\)".*/ (\1)/p' <<<"$line")
    printf '  %-48s %s%s\n' "$f" "${line##* }" "$reason"
  done <<<"$lines"
done
echo "reported: $(( ${#FIELDS[@]} - missing )) of ${#FIELDS[@]}"

echo; echo "==> Exporter log: profiling support, warnings, errors"
kubectl -n "$NS" logs "ds/$APP" --tail=400 2>/dev/null | grep -iE 'profiling|warn|error|skip' | tail -15 || echo "(none)"

echo; echo "==> Prometheus target job=$APP"
PROM="${PROM:-http://$(ip kps-kube-prometheus-stack-prometheus):9090}"
curl -fsS --max-time 10 "$PROM/api/v1/targets?state=active" |
  jq -r --arg job "$APP" '[.data.activeTargets[] | select(.labels.job == $job)]
    | if length == 0 then "NO TARGET (ServiceMonitor not picked up?)"
      else .[] | "\(.scrapeUrl)  health=\(.health)  error=\(.lastError)" end'