#!/usr/bin/env bash
# T7 (optional): llm-d Router standalone (Endpoint Picker + Envoy sidecar) in front of the vLLM pods (ADR-26).
#   ./scripts/t7-router.sh render [loadonly]  laptop: helm template + key checks (no cluster needed)
#   ./scripts/t7-router.sh on [loadonly]      VM: install/upgrade, wait, route 6 test requests, show where they went
#   ./scripts/t7-router.sh status             VM: pods, Service, requests per vLLM pod from Envoy's access log
#   ./scripts/t7-router.sh perpod <test>      VM: requests per vLLM pod (Prometheus) in a test's k6 window
#   ./scripts/t7-router.sh off                VM: uninstall (vLLM untouched)
# "loadonly" adds platform/llm-d-router/values-t7-loadonly.yaml (no prefix-cache scorer).
# k6 through the router (keep-alive on, the case a plain Service can't balance):
#   make test NAME=t7-epp PROFILE=steady ARGS='VUS=10 DURATION_S=360 CONN_REUSE=true BASE_URL=http://t7-router-epp.llm:8081 MODEL=<model>'
# MODEL is set so k6's setup doesn't send GET /v1/models through the router (only chat requests are routed).
set -euo pipefail
cd "$(dirname "$0")/.."

NS=llm
REL=t7-router
CHART=oci://ghcr.io/llm-d/charts/llm-d-router-standalone
VERSION="${T7_CHART_VERSION:-v1.1.0}"
VALUES=platform/llm-d-router/values-t7.yaml
LOADONLY=platform/llm-d-router/values-t7-loadonly.yaml
SVC="$REL-epp"
LOG_DIR="${LOG_DIR:-$HOME/obs}"

die() { echo "ERROR: $*" >&2; exit 1; }
log() { printf '\n==> %s\n' "$*"; }
usage() { sed -n '2,11p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }

check_variant() { [[ -z "${1:-}" || "${1:-}" == loadonly ]] || usage; }
values_args() {  # values_args [loadonly] -> helm -f arguments, one per line
  printf '%s\n' -f "$VALUES"
  if [[ "${1:-}" == loadonly ]]; then printf '%s\n' -f "$LOADONLY"; fi
}

model_name() {  # model served by vLLM, from the Deployment args (first positional arg of vllm serve)
  kubectl -n "$NS" get deploy vllm -o jsonpath='{.spec.template.spec.containers[0].args[0]}'
}

per_upstream() {  # requests per upstream pod from the Envoy access log (last N lines, default 2000)
  local ips
  ips=$(kubectl -n "$NS" get pods -l app.kubernetes.io/instance=vllm -o jsonpath='{range .items[*]}{.status.podIP}{"\t"}{.metadata.name}{"\n"}{end}')
  kubectl -n "$NS" logs "deploy/$SVC" -c envoy-proxy --tail="${1:-2000}" 2>/dev/null |
    grep '^{' | jq -r 'select(.method == "POST") | "\(.upstream // "none")\t\(.status)"' |
    awk -F'\t' -v ips="$ips" '
      BEGIN { n = split(ips, l, "\n"); for (i = 1; i <= n; i++) { split(l[i], p, "\t"); if (p[1] != "") name[p[1]] = p[2] } }
      { ip = $1; sub(/:[0-9]+$/, "", ip); k = (ip in name) ? name[ip] : $1 " (pod gone)"; c[k]++; cs[k "|" $2]++ }
      END { for (ks in cs) { split(ks, a, "|"); t[a[1]] = t[a[1]] " " a[2] ":" cs[ks] }
            for (k in c) printf "  %-34s %5d requests  (HTTP%s)\n", k, c[k], t[k] }' |
    sort
}

render() {
  check_variant "${1:-}"
  command -v helm >/dev/null || die "helm missing"
  local out=/tmp/t7-router.yaml
  # shellcheck disable=SC2046
  helm template "$REL" "$CHART" --version "$VERSION" -n "$NS" $(values_args "${1:-}") > "$out"
  echo "rendered -> $out"
  python3 - "$out" "$SVC" <<'PY'
import sys, yaml, collections
docs = [d for d in yaml.safe_load_all(open(sys.argv[1])) if d]
svc = sys.argv[2]
print("objects:", dict(collections.Counter(d["kind"] for d in docs)))
for d in docs:
    if d["kind"] == "Deployment":
        print(f"Deployment {d['metadata']['name']}")
        for c in d["spec"]["template"]["spec"]["containers"]:
            r = c.get("resources", {})
            print(f"  container {c['name']}: {c['image']}  requests={r.get('requests')} limits={r.get('limits')}")
            args = c.get("args", [])
            if "--endpoint-selector" in args:
                print("  endpoint selector:", args[args.index("--endpoint-selector") + 1])
    if d["kind"] == "Service" and d["metadata"]["name"] == svc:
        print(f"Service {svc} ports:", [(p["name"], p["port"]) for p in d["spec"]["ports"]])
    if d["kind"] == "ConfigMap":
        for k, v in (d.get("data") or {}).items():
            if k == "default-plugins.yaml":
                cfg = yaml.safe_load(v)
                prof = cfg["schedulingProfiles"][0]["plugins"]
                print("scheduling profile:", [(p["pluginRef"], p.get("weight")) for p in prof])
            if k == "envoy.yaml":
                print("Envoy upstream idle_timeout 4s:", "idle_timeout: 4s" in v)
print("InferencePool objects:", sum(d["kind"] == "InferencePool" for d in docs))
PY
}

on() {
  check_variant "${1:-}"
  local ready
  ready=$(kubectl -n "$NS" get deploy vllm -o jsonpath='{.status.readyReplicas}' 2>/dev/null || true)
  [[ "${ready:-0}" -ge 1 ]] || die "vLLM has no Ready pod"
  log "helm upgrade --install $REL $CHART --version $VERSION ${1:-}"
  # shellcheck disable=SC2046
  helm upgrade --install "$REL" "$CHART" --version "$VERSION" -n "$NS" $(values_args "${1:-}") --wait --timeout 5m
  kubectl -n "$NS" get pods -l "llm-d-router-standalone=$SVC" -o wide
  kubectl -n "$NS" get svc | grep -E "NAME|$REL"

  local ip model
  ip=$(kubectl -n "$NS" get svc "$SVC" -o jsonpath='{.spec.clusterIP}')
  model=$(model_name)
  log "6 chat requests through http://$SVC.$NS:8081 (ClusterIP $ip), one connection each"
  for i in 1 2 3 4 5 6; do
    curl -sS -o /dev/null --max-time 60 -w "  request $i: HTTP %{http_code} %{time_total}s\n" \
      "http://$ip:8081/v1/chat/completions" -H 'Content-Type: application/json' \
      -d "{\"model\":\"$model\",\"messages\":[{\"role\":\"user\",\"content\":\"Say hi ($i)\"}],\"max_tokens\":8,\"temperature\":0}" \
      || echo "  request $i: failed (curl exit $?)"
  done
  log "where they went (Envoy access log)"
  sleep 2; per_upstream 50
  log "EPP log: errors/warnings (last 200 lines)"
  kubectl -n "$NS" logs "deploy/$SVC" -c epp --tail=200 2>/dev/null | grep -iE '"level":"(error|warn)' | tail -5 || echo "  none"
  cat <<EOT

k6 through the router (keep-alive on):
  make test NAME=t7-epp PROFILE=steady ARGS='VUS=10 DURATION_S=360 CONN_REUSE=true BASE_URL=http://$SVC.$NS:8081 MODEL=$model'
EOT
}

status() {
  kubectl -n "$NS" get pods -o wide | grep -E "NAME|$REL|^vllm-"
  kubectl -n "$NS" get svc | grep -E "NAME|$REL"
  log "requests per vLLM pod (Envoy access log, last 2000 lines)"
  per_upstream 2000
}

perpod() {
  local dir="results/raw/${1:?usage: $0 perpod <test>}" prom s e d
  [[ -f "$dir/run-info.json" ]] || die "$dir/run-info.json not found"
  prom="http://$(kubectl -n monitoring get svc kps-kube-prometheus-stack-prometheus -o jsonpath='{.spec.clusterIP}'):9090"
  s=$(jq -r .start_epoch "$dir/run-info.json"); e=$(jq -r .end_epoch "$dir/run-info.json"); d=$(( e - s + 30 ))
  q() { curl -fsS "$prom/api/v1/query" --data-urlencode "query=$1" --data-urlencode "time=$(( e + 30 ))" |
        jq -r '.data.result[] | "\(.metric.pod)\t\(.value[1] | tonumber | . * 10 | round / 10)"'; }
  {
    echo "test $1: per vLLM pod, k6 window $(date -u -d "@$s" +%H:%M:%S)-$(date -u -d "@$e" +%H:%M:%S) UTC (+30 s)"
    echo "requests:";    q "sum by (pod) (increase(vllm:e2e_request_latency_seconds_count{namespace=\"$NS\",job=\"vllm\"}[${d}s]))" | sed 's/^/  /'
    echo "max running:"; q "max by (pod) (max_over_time(vllm:num_requests_running{namespace=\"$NS\",job=\"vllm\"}[${d}s]))" | sed 's/^/  /'
    echo "max waiting:"; q "max by (pod) (max_over_time(vllm:num_requests_waiting{namespace=\"$NS\",job=\"vllm\"}[${d}s]))" | sed 's/^/  /'
  } | tee "$dir/per-pod.txt"
}

off() {
  helm uninstall "$REL" -n "$NS" --wait 2>/dev/null || echo "$REL not installed"
  kubectl -n "$NS" get pods | grep "$REL" || echo "no $REL pods left"
}

cmd="${1:-}"; shift || true
case "$cmd" in
  render) render "$@" ;;
  on)     mkdir -p "$LOG_DIR"; on "$@" 2>&1 | tee "$LOG_DIR/t7-router-on-$(date -u +%Y%m%d-%H%M%S).log" ;;
  status) status ;;
  perpod) perpod "$@" ;;
  off)    off ;;
  *)      usage ;;
esac