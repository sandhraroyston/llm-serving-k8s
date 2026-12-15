#!/usr/bin/env bash
# Laptop or VM: ./scripts/pin-charts.sh [app ...]     (no argument = all apps; e.g. ./scripts/pin-charts.sh dcgm-exporter)
# 1) adds the Helm repos  2) writes the latest chart version into each argocd/apps/<app>.yaml
#    (the FIRST targetRevision in the file = the Helm chart source)  3) renders each chart with our values.
# Re-run whenever you want to bump versions, then review `git diff` and commit.
set -euo pipefail
cd "$(dirname "$0")/.."

declare -A REPOS=(
  [nvdp]=https://nvidia.github.io/k8s-device-plugin
  [prometheus-community]=https://prometheus-community.github.io/helm-charts
  [kedacore]=https://kedacore.github.io/charts
  [open-telemetry]=https://open-telemetry.github.io/opentelemetry-helm-charts
  [grafana-community]=https://grafana-community.github.io/helm-charts
  [dcgm]=https://nvidia.github.io/dcgm-exporter/helm-charts
)
for name in "${!REPOS[@]}"; do helm repo add "$name" "${REPOS[$name]}" --force-update >/dev/null; done
helm repo update >/dev/null

# app file | chart ref | release name | namespace | values file
APPS=(
  "nvidia-device-plugin|nvdp/nvidia-device-plugin|nvidia-device-plugin|nvidia-device-plugin|platform/nvidia-device-plugin/values.yaml"
  "kube-prometheus-stack|prometheus-community/kube-prometheus-stack|kps|monitoring|platform/kube-prometheus-stack/values.yaml"
  "keda|kedacore/keda|keda|keda|platform/keda/values.yaml"
  "otel-collector|open-telemetry/opentelemetry-collector|otel-collector|observability|platform/otel-collector/values.yaml"
  "tempo|grafana-community/tempo|tempo|observability|platform/tempo/values.yaml"
  "dcgm-exporter|dcgm/dcgm-exporter|dcgm-exporter|monitoring|platform/dcgm-exporter/values.yaml"
)

printf '%-24s %-45s %-12s %s\n' APP CHART VERSION RENDER
for row in "${APPS[@]}"; do
  IFS='|' read -r app ref release ns values <<<"$row"
  if (( $# > 0 )) && [[ " $* " != *" $app "* ]]; then continue; fi   # only the apps named on the command line
  ver=$(helm search repo "$ref" -o json | jq -r --arg r "$ref" '[.[] | select(.name==$r)][0].version // empty')
  [[ -n "$ver" ]] || { echo "No version found for $ref"; exit 1; }
  sed -i -E "0,/targetRevision:/s|targetRevision: .*|targetRevision: \"${ver}\"|" "argocd/apps/${app}.yaml"
  if helm template "$release" "$ref" --version "$ver" -n "$ns" -f "$values" >/dev/null 2>/tmp/render-"$app".err; then
    status="OK"
  else
    status="FAILED (see /tmp/render-${app}.err)"
  fi
  printf '%-24s %-45s %-12s %s\n' "$app" "$ref" "$ver" "$status"
done