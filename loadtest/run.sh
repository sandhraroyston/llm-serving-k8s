#!/usr/bin/env bash
# VM: run one k6 load test in the cluster and save everything about it to results/raw/<test-name>/.
#   ./loadtest/run.sh <test-name> <profile> [KEY=VALUE ...]
#   ./loadtest/run.sh dry-smoke smoke
#   ./loadtest/run.sh t3-ramp ramp
#   ./loadtest/run.sh t4-ramp ramp STAGE_SECONDS=300
#   ./loadtest/run.sh dry-burst steady VUS=10 DURATION_S=120
# Profiles and KEY=VALUE settings: see the header of loadtest/k6-chat.js.
# Output in results/raw/<test-name>/:
#   k6.log              full Job log            k6-summary.txt   per-stage table (p50/p95, req/s, tok/s, errors)
#   k6-summary.json     full k6 summary + stage windows (epoch ms) for scripts/collect-results.sh
#   run-info.json       start/end (from the k6 pod), exit code, settings, chart, image, vLLM pods + KV cache size
#   vllm-pods-before.txt / vllm-pods-after.txt
# FORCE=1 overwrites an existing results folder.
set -euo pipefail
cd "$(dirname "$0")/.."

NS=llm
JOB=k6-chat
die() { echo "ERROR: $*" >&2; exit 1; }
[[ $# -ge 2 ]] || die "usage: $0 <test-name> <profile> [KEY=VALUE ...]"
NAME="$1"; PROFILE="$2"; shift 2
[[ "$NAME" =~ ^[a-z0-9][a-z0-9-]*$ ]] || die "test name: lowercase letters, digits and '-' only"
case "$PROFILE" in smoke|warmup|baseline|ramp|steady|mixed) ;; *) die "profile must be smoke | warmup | baseline | ramp | steady | mixed";; esac
for kv in "$@"; do [[ "$kv" =~ ^[A-Z_][A-Z0-9_]*=.*$ ]] || die "bad setting '$kv' (expected KEY=VALUE)"; done
command -v jq >/dev/null || die "jq missing (sudo apt-get install -y jq)"

OUT="results/raw/$NAME"
if [[ -e "$OUT" && -z "${FORCE:-}" ]]; then die "$OUT already exists (pick another name, or FORCE=1)"; fi
mkdir -p "$OUT"
ts() { date +%H:%M:%S; }

# --- pre-flight: vLLM must be Ready, otherwise the test measures a restart ---------------------------------
ready=$(kubectl -n "$NS" get deploy vllm -o jsonpath='{.status.readyReplicas}' 2>/dev/null || true)
[[ "${ready:-0}" -ge 1 ]] || die "deploy/vllm has no Ready replica"

vllm_pods() {  # one line per vllm pod: name phase ready created node kv-tokens concurrency
  local p
  for p in $(kubectl -n "$NS" get pods -l app.kubernetes.io/instance=vllm -o jsonpath='{.items[*].metadata.name}'); do
    local kv conc
    kv=$(kubectl -n "$NS" logs "$p" -c vllm 2>/dev/null | grep -oE 'GPU KV cache size: [0-9,]+ tokens' | tail -1 | grep -oE '[0-9,]+' | tr -d , || true)
    conc=$(kubectl -n "$NS" logs "$p" -c vllm 2>/dev/null | grep -oE 'Maximum concurrency for [0-9,]+ tokens per request: [0-9.]+x' | tail -1 | grep -oE '[0-9.]+x$' || true)
    printf '%s\t%s\t%s\t%s\tkv_tokens=%s\tmax_concurrency=%s\n' "$p" \
      "$(kubectl -n "$NS" get pod "$p" -o jsonpath='{.status.phase}')" \
      "$(kubectl -n "$NS" get pod "$p" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}')" \
      "$(kubectl -n "$NS" get pod "$p" -o jsonpath='{.metadata.creationTimestamp}')" "${kv:-?}" "${conc:-?}"
  done
}
vllm_pods > "$OUT/vllm-pods-before.txt"
echo "[$(ts)] vLLM pods before the test:"; cat "$OUT/vllm-pods-before.txt"

# --- ConfigMaps: script + prompts, and the settings for this run -------------------------------------------
kubectl -n "$NS" create configmap k6-script \
  --from-file=loadtest/k6-chat.js --from-file=loadtest/prompts.json \
  --dry-run=client -o yaml | kubectl apply -f - >/dev/null
lits=(--from-literal="PROFILE=$PROFILE" --from-literal="TEST_NAME=$NAME")
for kv in "$@"; do lits+=(--from-literal="$kv"); done
kubectl -n "$NS" create configmap k6-env "${lits[@]}" --dry-run=client -o yaml | kubectl apply -f - >/dev/null

# --- start the Job -------------------------------------------------------------------------------------------
kubectl -n "$NS" delete job "$JOB" --ignore-not-found --wait=true >/dev/null
kubectl apply -f loadtest/k6-job.yaml >/dev/null
echo "[$(ts)] Job $JOB started: test=$NAME profile=$PROFILE ${*:-}"

pod=""
for _ in $(seq 1 150); do   # up to 5 min (first run pulls grafana/k6, ~36 MB)
  pod=$(kubectl -n "$NS" get pods -l job-name="$JOB" -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)
  phase=$(kubectl -n "$NS" get pod "$pod" -o jsonpath='{.status.phase}' 2>/dev/null || true)
  [[ "$phase" == Running || "$phase" == Succeeded || "$phase" == Failed ]] && break
  sleep 2
done
[[ -n "$pod" && -n "${phase:-}" && "$phase" != Pending ]] || { kubectl -n "$NS" describe pod -l job-name="$JOB" | tail -20; die "k6 pod did not start"; }
echo "[$(ts)] pod $pod $phase; k6 prints its summary when the test ends (progress output is off)"

{ kubectl -n "$NS" logs -f "$pod" || true; } |  # streams until k6 exits (the long JSON goes to the files only)
  sed -u '/=====K6_SUMMARY_JSON_BEGIN=====/,/=====K6_SUMMARY_JSON_END=====/d'
for _ in $(seq 1 60); do                      # Job status can lag the container exit by a few seconds
  done_=$(kubectl -n "$NS" get job "$JOB" -o jsonpath='{.status.succeeded}{.status.failed}')
  [[ -n "$done_" ]] && break
  sleep 2
done
kubectl -n "$NS" logs "$pod" > "$OUT/k6.log"   # complete copy (in case the stream was cut)

# --- results -------------------------------------------------------------------------------------------------
sed -n '/=====K6_SUMMARY_JSON_BEGIN=====/,/=====K6_SUMMARY_JSON_END=====/p' "$OUT/k6.log" | sed '1d;$d' > "$OUT/k6-summary.json"
if jq -e . "$OUT/k6-summary.json" >/dev/null 2>&1; then
  sed -n '/^test=/,/^thresholds failed/p' "$OUT/k6.log" > "$OUT/k6-summary.txt"
else
  echo "WARNING: no k6 summary JSON in the log (k6 crashed or was killed?): see $OUT/k6.log"
fi

term() { kubectl -n "$NS" get pod "$pod" -o jsonpath="{.status.containerStatuses[0].state.terminated.$1}"; }
started=$(term startedAt); finished=$(term finishedAt); code=$(term exitCode)
vllm_pods > "$OUT/vllm-pods-after.txt"

jq -n \
  --arg test "$NAME" --arg profile "$PROFILE" --arg settings "${*:-}" \
  --arg started "$started" --arg finished "$finished" --arg code "$code" \
  --arg chart "$(kubectl -n "$NS" get deploy vllm -o jsonpath='{.metadata.labels.helm\.sh/chart}')" \
  --arg image "$(kubectl -n "$NS" get deploy vllm -o jsonpath='{.spec.template.spec.containers[0].image}')" \
  --arg args "$(kubectl -n "$NS" get deploy vllm -o jsonpath='{.spec.template.spec.containers[0].args}')" \
  --arg gpus "$(kubectl get nodes -o jsonpath='{.items[0].status.allocatable.nvidia\.com/gpu}')" \
  --arg hpa "$(kubectl -n "$NS" get hpa -o name 2>/dev/null | tr '\n' ' ')" \
  --arg commit "$(git rev-parse --short HEAD 2>/dev/null || echo unknown)" \
  --rawfile before "$OUT/vllm-pods-before.txt" --rawfile after "$OUT/vllm-pods-after.txt" \
  '{test: $test, profile: $profile, settings: $settings,
    k6_started: $started, k6_finished: $finished,
    start_epoch: (if $started == "" then null else ($started | fromdateiso8601) end),
    end_epoch: (if $finished == "" then null else ($finished | fromdateiso8601) end),
    k6_exit_code: ($code | tonumber? // $code),
    vllm_chart: $chart, vllm_image: $image, vllm_args: $args, node_gpus_allocatable: $gpus, hpa: $hpa,
    repo_commit: $commit,
    vllm_pods_before: ($before | split("\n") | map(select(length > 0))),
    vllm_pods_after:  ($after  | split("\n") | map(select(length > 0)))}' > "$OUT/run-info.json"

echo
case "$code" in
  0)  echo "[$(ts)] k6 finished OK (all thresholds passed)";;
  99) echo "[$(ts)] k6 finished, THRESHOLDS FAILED (errors >= 1% or bad responses): that is a result, see the table";;
  *)  echo "[$(ts)] k6 exit code $code: check $OUT/k6.log";;
esac
echo "k6 ran $started -> $finished (UTC)"
ls -1 "$OUT"
echo "Next: ./scripts/collect-results.sh $NAME"
