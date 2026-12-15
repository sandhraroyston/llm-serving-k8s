#!/usr/bin/env bash
# VM: pull the server-side numbers for one load test out of Prometheus, before they are lost (kps has no
# persistent storage: a VM stop can drop the history). Run after ./loadtest/run.sh <test-name> ...
#   ./scripts/collect-results.sh <test-name>
# Reads   results/raw/<test>/run-info.json   (k6 start/end, from the k6 pod)
#         results/raw/<test>/k6-summary.json (per-stage windows, epoch ms)
# Writes  results/raw/<test>/prom-summary.json  one object per window: whole run + every k6 stage
#         results/raw/<test>/prom-summary.txt   the same as a table, next to k6's client-side numbers
#         results/raw/<test>/prom-timeseries.json  15 s series over the run: replicas, queue, running, KV cache, tok/s, GPU
#         results/raw/<test>/scaling-timeline.txt  when desired/available replicas changed (KEDA tests)
# Each value = PromQL evaluated at the window end over exactly the window length (increase()/max_over_time()),
# so stage numbers don't leak into each other (boundary fuzz: one scrape, 15 s).
set -euo pipefail
cd "$(dirname "$0")/.."

NS=llm
JOB=vllm
SEL="namespace=\"$NS\",job=\"$JOB\""
DEP="namespace=\"$NS\",deployment=\"vllm\""
GPU="job=\"dcgm-exporter\""                # DCGM exporter (Phase 6); without it the GPU columns are "-"
die() { echo "ERROR: $*" >&2; exit 1; }
[[ $# -eq 1 ]] || die "usage: $0 <test-name>"
DIR="results/raw/$1"
[[ -f "$DIR/run-info.json" ]] || die "$DIR/run-info.json not found (run ./loadtest/run.sh $1 <profile> first)"
command -v jq >/dev/null || die "jq missing"

if [[ -z "${PROM:-}" ]]; then
  PROM="http://$(kubectl -n monitoring get svc kps-kube-prometheus-stack-prometheus -o jsonpath='{.spec.clusterIP}'):9090"
fi

run_start=$(jq -r '.start_epoch' "$DIR/run-info.json")
run_end=$(jq -r '.end_epoch' "$DIR/run-info.json")
[[ "$run_start" =~ ^[0-9]+$ && "$run_end" =~ ^[0-9]+$ ]] || die "no start/end epoch in $DIR/run-info.json"

# Prometheus needs one more scrape after the end of the run (15 s) + rule/ingest slack.
wait_s=$(( run_end + 35 - $(date +%s) ))
if (( wait_s > 0 )); then echo "waiting ${wait_s}s for the last scrapes after the run ..."; sleep "$wait_s"; fi

q() {  # q <promql> <eval-time-epoch> -> first value or null
  curl -fsS --max-time 20 "$PROM/api/v1/query" --data-urlencode "query=$1" --data-urlencode "time=$2" |
    jq -r '.data.result[0].value[1] // "null"' || echo null
}

# --- windows: whole run (from the k6 pod) + each k6 stage (from k6-summary.json) ------------------------------
windows=$(jq -nc --argjson s "$run_start" --argjson e "$run_end" '[{name: "run", start: $s, end: $e, vus: null}]')
if [[ -f "$DIR/k6-summary.json" ]] && jq -e '.stages[0].start_ms' "$DIR/k6-summary.json" >/dev/null 2>&1; then
  windows=$(jq -c --argjson w "$windows" '. as $k
    | ($w | .[0].k6 = {requests: $k.total.requests, error_rate: $k.total.error_rate, p50_s: $k.total.p50_s, p95_s: $k.total.p95_s})
      + [$k.stages[] | {name: .stage, start: (.start_ms/1000|floor), end: (.end_ms/1000|floor), vus: .vus,
                        k6: {requests, req_per_s, gen_tokens_per_s, error_rate, p50_s, p95_s}}]' "$DIR/k6-summary.json")
fi

collect_window() {  # collect_window <start> <end> -> JSON object with all metrics
  local s="$1" e="$2" d r
  d=$(( e - s )); (( d < 30 )) && d=30      # at least two scrapes
  r="${d}s"
  local -a names=(
    requests req_per_s gen_tokens_per_s prompt_tokens_per_s
    e2e_p50_s e2e_p95_s e2e_p99_s ttft_p50_s ttft_p95_s itl_p50_s itl_p95_s
    queue_p95_s prefill_p95_s decode_p95_s error_rate_5xx
    waiting_max running_max kv_cache_usage_max preemptions replicas_available_max replicas_desired_max
    ttft_avg_s tpot_avg_s
    gpu_dram_avg gpu_sm_avg gpu_sm_occupancy_avg gpu_tensor_avg gpu_fp32_avg
    gpu_power_avg_w gpu_clock_avg_mhz gpu_power_cap_share gpu_temp_max_c gpu_energy_j
    spec_accept_rate spec_tokens_per_draft
  )
  local -a exprs=(
    "sum(increase(vllm:e2e_request_latency_seconds_count{$SEL}[$r]))"
    "sum(increase(vllm:e2e_request_latency_seconds_count{$SEL}[$r])) / $d"
    "sum(increase(vllm:generation_tokens_total{$SEL}[$r])) / $d"
    "sum(increase(vllm:prompt_tokens_total{$SEL}[$r])) / $d"
    "histogram_quantile(0.50, sum by (le) (increase(vllm:e2e_request_latency_seconds_bucket{$SEL}[$r])))"
    "histogram_quantile(0.95, sum by (le) (increase(vllm:e2e_request_latency_seconds_bucket{$SEL}[$r])))"
    "histogram_quantile(0.99, sum by (le) (increase(vllm:e2e_request_latency_seconds_bucket{$SEL}[$r])))"
    "histogram_quantile(0.50, sum by (le) (increase(vllm:time_to_first_token_seconds_bucket{$SEL}[$r])))"
    "histogram_quantile(0.95, sum by (le) (increase(vllm:time_to_first_token_seconds_bucket{$SEL}[$r])))"
    "histogram_quantile(0.50, sum by (le) (increase(vllm:inter_token_latency_seconds_bucket{$SEL}[$r])))"
    "histogram_quantile(0.95, sum by (le) (increase(vllm:inter_token_latency_seconds_bucket{$SEL}[$r])))"
    "histogram_quantile(0.95, sum by (le) (increase(vllm:request_queue_time_seconds_bucket{$SEL}[$r])))"
    "histogram_quantile(0.95, sum by (le) (increase(vllm:request_prefill_time_seconds_bucket{$SEL}[$r])))"
    "histogram_quantile(0.95, sum by (le) (increase(vllm:request_decode_time_seconds_bucket{$SEL}[$r])))"
    "(sum(increase(http_requests_total{$SEL,handler=~\"/v1/.*\",status=\"5xx\"}[$r])) or vector(0)) / sum(increase(http_requests_total{$SEL,handler=~\"/v1/.*\"}[$r]))"
    "max_over_time(sum(vllm:num_requests_waiting{$SEL})[$r:15s])"
    "max_over_time(sum(vllm:num_requests_running{$SEL})[$r:15s])"
    "max_over_time(max(vllm:kv_cache_usage_perc{$SEL})[$r:15s])"
    "sum(increase(vllm:num_preemptions_total{$SEL}[$r]))"
    "max_over_time(kube_deployment_status_replicas_available{$DEP}[$r])"
    "max_over_time(kube_deployment_spec_replicas{$DEP}[$r])"
    # exact means (sum / count): no histogram-bucket interpolation. tpot = decode time per output token after the first
    "sum(increase(vllm:time_to_first_token_seconds_sum{$SEL}[$r])) / sum(increase(vllm:time_to_first_token_seconds_count{$SEL}[$r]))"
    "sum(increase(vllm:request_time_per_output_token_seconds_sum{$SEL}[$r])) / sum(increase(vllm:request_time_per_output_token_seconds_count{$SEL}[$r]))"
    "max(avg_over_time(DCGM_FI_PROF_DRAM_UTIL_RATIO{$GPU}[$r]))"
    "max(avg_over_time(DCGM_FI_PROF_SM_UTIL_RATIO{$GPU}[$r]))"
    "max(avg_over_time(DCGM_FI_PROF_SM_OCCUPANCY_RATIO{$GPU}[$r]))"
    "max(avg_over_time(DCGM_FI_PROF_TENSOR_UTIL_RATIO{$GPU}[$r]))"
    "max(avg_over_time(DCGM_FI_PROF_FP32_UTIL_RATIO{$GPU}[$r]))"
    "max(avg_over_time(DCGM_FI_DEV_BOARD_POWER_WATTS{$GPU}[$r]))"
    "max(avg_over_time(DCGM_FI_DEV_SM_CLOCK_HERTZ{$GPU}[$r])) / 1e6"
    # an inactive clock reason has no series (not 0): sum over the window / scrapes / 12 samples, and 0 if DCGM is up without it
    "clamp_max(sum(sum_over_time(DCGM_EXP_CLOCK_EVENTS_COUNT{$GPU,clock_event=\"power_cap\"}[$r])) / ($d / 15) / 12, 1) or sum(count_over_time(DCGM_FI_DEV_BOARD_POWER_WATTS{$GPU}[$r])) * 0"
    "max(max_over_time(DCGM_FI_DEV_GPU_TEMP_CELSIUS{$GPU}[$r]))"
    "sum(increase(DCGM_FI_DEV_GPU_ENERGY_JOULES_TOTAL{$GPU}[$r]))"
    # speculative decoding (no series without it): accepted / proposed draft tokens; tokens per step that had a draft
    "sum(increase(vllm:spec_decode_num_accepted_tokens_total{$SEL}[$r])) / sum(increase(vllm:spec_decode_num_draft_tokens_total{$SEL}[$r]))"
    "1 + sum(increase(vllm:spec_decode_num_accepted_tokens_total{$SEL}[$r])) / sum(increase(vllm:spec_decode_num_drafts_total{$SEL}[$r]))"
  )
  local i json="{}"
  for i in "${!names[@]}"; do
    json=$(jq -c --arg k "${names[$i]}" --arg v "$(q "${exprs[$i]}" "$e")" \
      '. + {($k): ($v | if . == "null" or . == "NaN" then null else tonumber end)}' <<<"$json")
  done
  echo "$json"
}

echo "Prometheus $PROM, test $1, run $(date -u -d "@$run_start" +%H:%M:%S)-$(date -u -d "@$run_end" +%H:%M:%S) UTC"
results="[]"
while read -r w; do
  name=$(jq -r .name <<<"$w"); s=$(jq -r .start <<<"$w"); e=$(jq -r .end <<<"$w")
  printf '  %-10s %s s ... ' "$name" "$(( e - s ))"
  m=$(collect_window "$s" "$e")
  results=$(jq -c --argjson w "$w" --argjson m "$m" '. + [$w + {seconds: ($w.end - $w.start), prom: $m}]' <<<"$results")
  echo ok
done < <(jq -c '.[]' <<<"$windows")

jq -n --arg test "$1" --arg prom "$PROM" --argjson w "$results" \
  '{test: $test, prometheus: $prom, selector: {namespace: "llm", job: "vllm"},
    note: "server-side (vLLM histograms, 15 s scrapes); k6 = client-side numbers of the same window", windows: $w}' \
  > "$DIR/prom-summary.json"

# --- table: server (Prometheus) next to client (k6) ---------------------------------------------------------
{
  echo "test $1 · server = Prometheus (vLLM), client = k6 · latencies in s"
  printf '%-10s %4s %5s %7s %7s %7s %7s %7s %7s %7s %6s %5s %5s %4s\n' \
    window VUs sec "req/s" "tok/s" "p50" "p95" "k6p95" "ttft95" "itl50" "5xx%" wait kv% rep
  jq -r '.windows[] | [ .name, (.vus // "-"), .seconds,
      .prom.req_per_s, .prom.gen_tokens_per_s, .prom.e2e_p50_s, .prom.e2e_p95_s, (.k6.p95_s // null),
      .prom.ttft_p95_s, .prom.itl_p50_s,
      (if .prom.error_rate_5xx == null then null else .prom.error_rate_5xx * 100 end),
      .prom.waiting_max, (if .prom.kv_cache_usage_max == null then null else .prom.kv_cache_usage_max * 100 end),
      .prom.replicas_available_max ]
    | map(if . == null then "-" elif type == "number" then (. * 1000 | round / 1000 | tostring) else tostring end) | @tsv' \
    "$DIR/prom-summary.json" |
    awk -F'\t' '{printf "%-10s %4s %5s %7s %7s %7s %7s %7s %7s %7s %6s %5s %5s %4s\n", $1,$2,$3,$4,$5,$6,$7,$8,$9,$10,$11,$12,$13,$14}'
  echo "(p50/p95 = server e2e; k6p95 = client p95 incl. network + HTTP; wait = max queued requests; kv% = max KV-cache use; rep = max available replicas)"
  echo
  echo "GPU (DCGM, averages over the window) and time per token"
  printf '%-10s %4s %8s %8s %6s %6s %6s %6s %6s %7s %6s %6s %6s %7s %5s %5s\n' \
    window VUs "ms/tok" "ttft ms" "dram%" "sm%" "occ%" "tens%" "fp32%" "power W" "MHz" "cap%" "max C" "J/tok" "acc%" "t/dr"
  jq -r 'def pct: if . == null then null else . * 100 end; def ms: if . == null then null else . * 1000 end;
    .windows[] | .prom as $p | [ .name, (.vus // "-"), ($p.tpot_avg_s | ms), ($p.ttft_avg_s | ms),
      ($p.gpu_dram_avg | pct), ($p.gpu_sm_avg | pct), ($p.gpu_sm_occupancy_avg | pct), ($p.gpu_tensor_avg | pct), ($p.gpu_fp32_avg | pct),
      $p.gpu_power_avg_w, $p.gpu_clock_avg_mhz, ($p.gpu_power_cap_share | pct), $p.gpu_temp_max_c,
      (if $p.gpu_energy_j == null or ($p.gen_tokens_per_s // 0) == 0 then null
       else $p.gpu_energy_j / ($p.gen_tokens_per_s * ([.seconds, 30] | max)) end), ($p.spec_accept_rate | pct), $p.spec_tokens_per_draft ]
    | map(if . == null then "-" elif type == "number" then (. * 100 | round / 100 | tostring) else tostring end) | @tsv' \
    "$DIR/prom-summary.json" |
    awk -F'\t' '{printf "%-10s %4s %8s %8s %6s %6s %6s %6s %6s %7s %6s %6s %6s %7s %5s %5s\n", $1,$2,$3,$4,$5,$6,$7,$8,$9,$10,$11,$12,$13,$14,$15,$16}'
  echo "(ms/tok = mean decode time per output token; dram% ~80 = memory bandwidth full; cap% = time held down by the power limit; acc% / t/dr = draft tokens accepted / tokens per drafted step)"
} | tee "$DIR/prom-summary.txt"

# --- 15 s time series from 1 min before the run to 10 min after it (or now): KEDA scale-down --------------
qr() {  # qr <name> <promql> -> {"name": [[t, v], ...]}
  curl -fsS --max-time 30 "$PROM/api/v1/query_range" --data-urlencode "query=$2" \
    --data-urlencode "start=$(( run_start - 60 ))" --data-urlencode "end=$(( $(date +%s) < run_end + 600 ? $(date +%s) : run_end + 600 ))" \
    --data-urlencode "step=15" |
    jq -c --arg n "$1" '{($n): ((.data.result[0].values // []) | map([.[0], (.[1] | tonumber)]))}'
}
{
  qr replicas_desired   "max(kube_deployment_spec_replicas{$DEP})"
  qr replicas_available "max(kube_deployment_status_replicas_available{$DEP})"
  qr waiting            "sum(vllm:num_requests_waiting{$SEL})"
  qr running            "sum(vllm:num_requests_running{$SEL})"
  qr kv_cache_usage     "max(vllm:kv_cache_usage_perc{$SEL})"
  qr gen_tokens_per_s   "sum(rate(vllm:generation_tokens_total{$SEL}[1m]))"
  qr gpu_dram           "max(DCGM_FI_PROF_DRAM_UTIL_RATIO{$GPU})"
  qr gpu_sm             "max(DCGM_FI_PROF_SM_UTIL_RATIO{$GPU})"
  qr gpu_power_w        "max(DCGM_FI_DEV_BOARD_POWER_WATTS{$GPU})"
  qr gpu_clock_mhz      "max(DCGM_FI_DEV_SM_CLOCK_HERTZ{$GPU}) / 1e6"
} | jq -s --argjson s "$run_start" --argjson e "$run_end" 'add + {run_start: $s, run_end: $e, step_s: 15}' > "$DIR/prom-timeseries.json"

# --- scaling timeline: every change of desired / available replicas -----------------------------------------
jq -r '
  . as $d
  | ([ $d.replicas_desired[]   | {t: .[0], what: "desired",   v: .[1]} ]
     + [ $d.replicas_available[] | {t: .[0], what: "available", v: .[1]} ])
  | group_by(.what) | map( reduce .[] as $x ([]; if length == 0 or .[-1].v != $x.v then . + [$x] else . end) ) | add
  | sort_by(.t)[]
    | (.t - $d.run_start) as $off
  | "\(.t | strftime("%H:%M:%S")) UTC  \(if $off < 0 then "" else "+" end)\($off)s  \(.what)=\(.v)"' \
  "$DIR/prom-timeseries.json" > "$DIR/scaling-timeline.txt" 2>/dev/null || true
echo
echo "replica changes (desired/available), +s from the k6 start:"
cat "$DIR/scaling-timeline.txt"
echo
ls -1 "$DIR"