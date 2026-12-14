#!/usr/bin/env bash
# VM: observability checks for Phase 3 (S9 + S10). Talks to Prometheus and Tempo through their ClusterIPs
# (the node can reach ClusterIPs directly), so no port-forward or tunnel is needed for these checks.
#   ./scripts/obs-check.sh status          # Argo CD apps, vllm scrape target, vllm rule group, active alerts, dashboard
#   ./scripts/obs-check.sh traffic [N] [C] # N chat requests (default 10), C at a time (default 1), via svc/vllm
#   ./scripts/obs-check.sh alert-test      # VLLMTargetDown test: auto-sync off, scale to 0, wait firing, restore, wait resolved
#   ./scripts/obs-check.sh startup         # newest Running vllm pod: created -> Ready seconds, compile / cache / KV lines, cache folders
#   ./scripts/obs-check.sh traces [kind]   # OTel Collector + Tempo: recent vllm traces (kind: request (default) | startup | all)
# Everything printed is also appended to ~/obs/<command>-<timestamp>.log (without colour codes).
set -euo pipefail

NS=llm
APP=vllm
CMD="${1:-status}"
OUT_DIR="$HOME/obs"
mkdir -p "$OUT_DIR"
LOG_FILE="$OUT_DIR/${CMD}-$(date +%Y%m%d-%H%M%S).log"

# Colour only when printing to a terminal (checked before stdout is redirected to tee); NO_COLOR=1 turns it off.
if [[ -t 1 && -z "${NO_COLOR:-}" ]]; then C_ON=$'\033[1;32m'; C_OFF=$'\033[0m'; else C_ON=""; C_OFF=""; fi
# Terminal gets the output as is; the log file gets it with any ANSI escape codes removed (kubectl/curl never add any, but be safe).
exec > >(tee >(sed -u 's/\x1b\[[0-9;]*[A-Za-z]//g' >>"$LOG_FILE")) 2>&1

log()  { printf '\n%s==> %s%s\n' "$C_ON" "$*" "$C_OFF"; }
ts()   { date +%H:%M:%S; }
need() { command -v "$1" >/dev/null || { echo "missing: $1 (sudo apt-get install -y $1)"; exit 1; }; }
need jq; need curl; need kubectl
cols() { if command -v column >/dev/null; then column -t -s $'\t'; else cat; fi; }

svc_url() {  # svc_url <namespace> <service> <port> -> http://<clusterIP>:<port>
  local ip
  ip=$(kubectl -n "$1" get svc "$2" -o jsonpath='{.spec.clusterIP}')
  echo "http://${ip}:$3"
}
PROM="${PROM:-$(svc_url monitoring kps-kube-prometheus-stack-prometheus 9090)}"

prom_query() {  # instant PromQL query -> JSON
  curl -fsS --max-time 10 "$PROM/api/v1/query" --data-urlencode "query=$1"
}

vllm_alerts() {  # one line per active VLLM* alert: name state activeAt
  curl -fsS --max-time 10 "$PROM/api/v1/alerts" |
    jq -r '.data.alerts[] | select(.labels.alertname | startswith("VLLM"))
           | "\(.labels.alertname)\t\(.state)\tsince \(.activeAt)"'
}

# ---------------------------------------------------------------------------------------------
status() {
  log "Argo CD applications"
  kubectl -n argocd get applications -o custom-columns='NAME:.metadata.name,SYNC:.status.sync.status,HEALTH:.status.health.status,REVISION:.status.sync.revision' |
    awk 'NR==1 {print; next} {printf "%-22s %-10s %-10s %.7s\n", $1, $2, $3, $4}'

  log "Chart version deployed + pods in $NS"
  kubectl -n "$NS" get deploy "$APP" -o jsonpath='{.metadata.labels.helm\.sh/chart}{"\n"}'
  kubectl -n "$NS" get pods -o wide

  log "Prometheus ($PROM): scrape target job=$APP"
  curl -fsS --max-time 10 "$PROM/api/v1/targets?state=active" |
    jq -r --arg ns "$NS" --arg job "$APP" '
      [.data.activeTargets[] | select(.labels.namespace==$ns and .labels.job==$job)]
      | if length==0 then "NO TARGET (ServiceMonitor not picked up, or no pod)"
        else .[] | "\(.scrapePool)  \(.scrapeUrl)  health=\(.health)  lastScrape=\(.lastScrape)  error=\(.lastError)" end'

  log "Prometheus: rule group '$APP'"
  curl -fsS --max-time 10 "$PROM/api/v1/rules?type=alert" |
    jq -r --arg g "$APP" '
      [.data.groups[] | select(.name==$g)]
      | if length==0 then "RULE GROUP NOT LOADED"
        else .[0].rules[] | "\(.name)\thealth=\(.health)\tstate=\(.state)\(if .lastError != "" and .lastError != null then "\terror=" + .lastError else "" end)" end' |
    cols

  log "Active VLLM* alerts (pending/firing)"
  local active
  active=$(vllm_alerts || true)
  if [[ -n "$active" ]]; then echo "$active" | cols; else echo "none"; fi

  log "A few live numbers"
  for q in \
    "count(count by (__name__) ({namespace=\"$NS\",job=\"$APP\",__name__=~\"vllm:.*\"}))" \
    "sum(vllm:e2e_request_latency_seconds_count{namespace=\"$NS\",job=\"$APP\"})" \
    "sum(vllm:num_requests_running{namespace=\"$NS\",job=\"$APP\"})" \
    "max(vllm:kv_cache_usage_perc{namespace=\"$NS\",job=\"$APP\"})" ; do
    printf '%-95s = %s\n' "$q" "$(prom_query "$q" | jq -r '.data.result[0].value[1] // "no data"')"
  done
  echo "(1st = number of distinct vllm: metric names; 2nd = requests finished since the pod started)"

  log "Grafana dashboard ConfigMap + sidecar"
  kubectl -n "$NS" get configmap -l grafana_dashboard=1
  kubectl -n monitoring logs deploy/kps-grafana -c grafana-sc-dashboard --tail=500 2>/dev/null |
    grep -i 'vllm' | tail -3 || echo "(no sidecar log line mentioning vllm yet)"
}

# ---------------------------------------------------------------------------------------------
PF_PID=""
start_pf() {
  kubectl -n "$NS" port-forward "svc/$APP" 18000:8000 >/dev/null 2>&1 &
  PF_PID=$!
  for _ in $(seq 1 20); do curl -fsS --max-time 2 localhost:18000/health >/dev/null 2>&1 && return 0; sleep 1; done
  echo "port-forward to svc/$APP failed (is the pod Ready?)"; exit 1
}
stop_pf() { [[ -n "$PF_PID" ]] && kill "$PF_PID" 2>/dev/null || true; }

one_request() {  # prints: http_code seconds
  curl -sS -o /dev/null -w '%{http_code} %{time_total}\n' --max-time 120 \
    localhost:18000/v1/chat/completions -H 'Content-Type: application/json' \
    -d "{\"model\":\"$MODEL\",\"messages\":[{\"role\":\"user\",\"content\":\"In two sentences, what does a Kubernetes Service do? ($1)\"}],\"max_tokens\":64}"
}

traffic() {
  local n="${1:-10}" c="${2:-1}"
  trap stop_pf EXIT
  start_pf
  MODEL=$(curl -fsS localhost:18000/v1/models | jq -r '.data[0].id')
  export MODEL; export -f one_request
  log "$n chat requests, $c at a time, model $MODEL (max_tokens 64)"
  seq 1 "$n" | xargs -P "$c" -I{} bash -c 'one_request {}' | tee "$OUT_DIR/traffic-last.txt"
  awk '{n++; t+=$2; if ($1!=200) e++} END {printf "requests=%d errors=%d mean=%.2fs\n", n, e, t/n}' "$OUT_DIR/traffic-last.txt"
  echo "Dashboard: stats need ~1-5 min of data (5m windows); graphs update every 10 s."
}

# ---------------------------------------------------------------------------------------------
# The root app (app-of-apps) has selfHeal, so a manual change to the vllm Application's syncPolicy would be
# reverted within seconds. So: auto-sync off on root AND vllm, test, then turn root back on; root re-applies
# the vllm Application from Git (auto-sync on again), and vllm's selfHeal scales the Deployment back to 1.
ROOT_AUTO='{"spec":{"syncPolicy":{"automated":{"prune":true,"selfHeal":true}}}}'
restore_sync() {
  echo "[$(ts)] restoring auto-sync on root (root then restores the vllm Application from Git)"
  kubectl -n argocd patch application root --type merge -p "$ROOT_AUTO" >/dev/null || true
}

alert_test() {
  local t0 state="" last=""
  log "Before: active VLLM* alerts"; vllm_alerts || true
  trap restore_sync EXIT
  echo "[$(ts)] auto-sync OFF on root and $APP"
  kubectl -n argocd patch application root --type merge -p '{"spec":{"syncPolicy":{"automated":null}}}' >/dev/null
  kubectl -n argocd patch application "$APP" --type merge -p '{"spec":{"syncPolicy":{"automated":null}}}' >/dev/null
  echo "[$(ts)] scaling deploy/$APP to 0"
  kubectl -n "$NS" scale deploy "$APP" --replicas=0
  t0=$(date +%s)

  log "Waiting for VLLMTargetDown to fire (rule: absent(up==1) for 1m; expect pending ~15-30 s, firing ~75-90 s)"
  while :; do
    state=$(curl -fsS --max-time 10 "$PROM/api/v1/alerts" |
      jq -r '[.data.alerts[] | select(.labels.alertname=="VLLMTargetDown") | .state][0] // "inactive"')
    [[ "$state" != "$last" ]] && echo "[$(ts)] +$(( $(date +%s) - t0 ))s VLLMTargetDown=$state" && last="$state"
    [[ "$state" == "firing" ]] && break
    (( $(date +%s) - t0 > 300 )) && { echo "not firing after 5 min: check /rules and /alerts"; break; }
    sleep 5
  done
  echo ">>> Screenshot now: Prometheus http://localhost:9090/alerts (alert-firing.png). Press Enter to restore."
  read -r _

  restore_sync; trap - EXIT
  t0=$(date +%s)
  log "Waiting for Argo CD to scale $APP back to 1, the pod to be Ready (warm start ~3 min) and the alert to resolve"
  last=""
  while :; do
    local ready
    ready=$(kubectl -n "$NS" get deploy "$APP" -o jsonpath='{.status.readyReplicas}' 2>/dev/null || true)
    state=$(curl -fsS --max-time 10 "$PROM/api/v1/alerts" |
      jq -r '[.data.alerts[] | select(.labels.alertname=="VLLMTargetDown") | .state][0] // "inactive"')
    local now="ready=${ready:-0} alert=$state"
    [[ "$now" != "$last" ]] && echo "[$(ts)] +$(( $(date +%s) - t0 ))s $now" && last="$now"
    [[ "${ready:-0}" -ge 1 && "$state" == "inactive" ]] && break
    (( $(date +%s) - t0 > 900 )) && { echo "not recovered after 15 min"; break; }
    sleep 5
  done
  kubectl -n argocd get applications root "$APP" -o custom-columns='NAME:.metadata.name,SYNC:.status.sync.status,HEALTH:.status.health.status,AUTO:.spec.syncPolicy.automated'
  echo "Timeline saved in $LOG_FILE"
}

# ---------------------------------------------------------------------------------------------
newest_pod() {  # newest vllm pod in phase $1 (empty if none). Skips Failed leftovers such as UnexpectedAdmissionError.
  kubectl -n "$NS" get pods -l app.kubernetes.io/instance="$APP" --field-selector="status.phase=$1" \
    --sort-by=.metadata.creationTimestamp -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' | tail -n 1
}

startup() {
  local pod created ready others
  pod=$(newest_pod Running)
  if [[ -z "$pod" ]]; then
    pod=$(newest_pod Pending)
    [[ -z "$pod" ]] && { echo "no Running or Pending $APP pod in $NS"; kubectl -n "$NS" get pods; return 1; }
    echo "no Running pod yet: showing Pending pod $pod"
  fi
  others=$(kubectl -n "$NS" get pods -l app.kubernetes.io/instance="$APP" --no-headers 2>/dev/null | awk -v p="$pod" '$1 != p' || true)
  [[ -n "$others" ]] && { echo "other vllm pods (ignored; delete Failed/Error leftovers with kubectl -n $NS delete pod <name>):"; echo "$others"; }
  created=$(kubectl -n "$NS" get pod "$pod" -o jsonpath='{.metadata.creationTimestamp}')
  ready=$(kubectl -n "$NS" get pod "$pod" -o jsonpath='{.status.conditions[?(@.type=="Ready")].lastTransitionTime}')
  log "Pod $pod"
  echo "created $created  ready $ready  restarts $(kubectl -n "$NS" get pod "$pod" -o jsonpath='{.status.containerStatuses[0].restartCount}')"
  if [[ -n "$ready" ]] && kubectl -n "$NS" get pod "$pod" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' | grep -q True; then
    echo "START (pod created -> Ready): $(( $(date -d "$ready" +%s) - $(date -d "$created" +%s) )) s   (Phase 3: warm + compile cache 122 s, cold compile cache 190 s; Phase 2 warm 174 s)"
  else
    echo "not Ready yet"
  fi
  log "Startup log lines (model load, compile, KV cache, CUDA graphs, tracing)"
  kubectl -n "$NS" logs "$pod" -c vllm 2>/dev/null |
    grep -E 'Model loading took|torch.compile|compil|[Cc]ache|KV cache|[Mm]aximum concurrency|CUDA graph|init engine|otlp|[Tt]rac(e|ing)|Application startup complete' |
    grep -v 'GET /' | sed 's/^.*\(INFO\|WARNING\|ERROR\)/\1/' | head -40 || true
  log "Cache folders on the PVC"
  kubectl -n "$NS" exec "$pod" -c vllm -- sh -c 'du -sh /root/.cache/huggingface/* 2>/dev/null; env | grep -E "^(VLLM_CACHE_ROOT|TRITON_CACHE_DIR|OTEL_)"'
}

# ---------------------------------------------------------------------------------------------
traces() {
  local kind="${1:-request}" tempo q
  tempo="${TEMPO:-$(svc_url observability tempo 3200)}"
  # TraceQL matches a trace if ANY span matches, so filter on the span name (not "name != ..."):
  # every finished request = one root span "llm_request"; every vLLM start = "Overall Loading" (51 spans).
  case "$kind" in
    request) q='{resource.service.name="vllm" && name="llm_request"}' ;;
    startup) q='{resource.service.name="vllm" && name="Overall Loading"}' ;;
    all)     q='{resource.service.name="vllm"}' ;;
    *) echo "traces kind must be request | startup | all"; exit 1 ;;
  esac
  log "OTel Collector: last log lines with errors (empty = good)"
  kubectl -n observability logs deploy/otel-collector --since=30m 2>/dev/null | grep -iE 'error|fail|refused' | tail -5 || true
  log "Tempo ($tempo): last vllm traces, TraceQL $q  (new spans can take ~1 min to be searchable)"
  curl -fsS --max-time 10 -G "$tempo/api/search" --data-urlencode "q=$q" --data-urlencode "limit=10" \
    --data-urlencode "start=$(( $(date +%s) - 3600 ))" --data-urlencode "end=$(date +%s)" |
    tee "$OUT_DIR/traces-last.json" |
    jq -r '.traces // [] | if length==0 then "NO TRACES in the last hour" else .[] |
           "\(.traceID)  \(.rootServiceName)  \(.rootTraceName)  \(.durationMs // 0) ms" end'
  local id
  id=$(jq -r '.traces[0].traceID // empty' "$OUT_DIR/traces-last.json")
  [[ -z "$id" ]] && return 0
  log "Span attributes of trace $id"
  curl -fsS --max-time 10 -H 'Accept: application/json' "$tempo/api/traces/$id" |
    jq -r '[.. | objects | select(has("attributes")) | .attributes[]? | "\(.key) = \(.value | to_entries[0].value)"] | unique[]' | head -40
  echo "Grafana: Explore -> Tempo -> TraceQL $q  (clear any trace ID from the query box first)"
}

case "$CMD" in
  status)     status ;;
  traffic)    traffic "${2:-10}" "${3:-1}" ;;
  alert-test) alert_test ;;
  startup)    startup ;;
  traces)     traces "${2:-request}" ;;
  *) echo "Usage: $0 status | traffic [N] [C] | alert-test | startup | traces [request|startup|all]"; exit 1 ;;
esac