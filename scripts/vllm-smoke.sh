#!/usr/bin/env bash
# VM: ./scripts/vllm-smoke.sh [model] [extra vllm args...]
#   ./scripts/vllm-smoke.sh                                                   # Qwen/Qwen2.5-1.5B-Instruct (ungated, small)
#   ./scripts/vllm-smoke.sh hugging-quants/Meta-Llama-3.1-8B-Instruct-AWQ-INT4  # needs the hf-token Secret
# Runs vLLM as a bare pod (no chart) in namespace llm, waits until it serves, sends one chat request,
# records the timings, the vllm: metric names and the interesting startup log lines, then deletes the pod.
# Results go to ~/smoke/<model>/ (log, reply, metric names, summary). KEEP=1 keeps the pod running.
set -euo pipefail

MODEL="${1:-Qwen/Qwen2.5-1.5B-Instruct}"
if [[ $# -gt 0 ]]; then shift; fi
IMAGE="${IMAGE:-vllm/vllm-openai:v0.26.0}"
NS=llm
POD=vllm-smoke
OUT="$HOME/smoke/$(echo "$MODEL" | tr '/:' '__')"
mkdir -p "$OUT"

log() { printf '\n\033[1;32m==> %s\033[0m\n' "$*"; }
PF_PID=""
cleanup() {
  [[ -n "$PF_PID" ]] && kill "$PF_PID" 2>/dev/null || true
  if [[ "${KEEP:-0}" != "1" ]]; then kubectl -n "$NS" delete pod "$POD" --ignore-not-found --wait=false >/dev/null; fi
}
trap cleanup EXIT

kubectl get ns "$NS" >/dev/null 2>&1 || kubectl create namespace "$NS"
kubectl -n "$NS" delete pod "$POD" --ignore-not-found --wait=true >/dev/null

EXTRA=""
for a in "$@"; do EXTRA+="        - \"${a}\""$'\n'; done

log "Starting $POD: $MODEL ($IMAGE)"
kubectl apply -f - <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: ${POD}
  namespace: ${NS}
  labels:
    app: vllm-smoke
spec:
  runtimeClassName: nvidia
  restartPolicy: Never
  containers:
    - name: vllm
      image: ${IMAGE}
      args:
        - "${MODEL}"
        - "--dtype=half"
        - "--max-model-len=4096"
${EXTRA}      env:
        - name: HF_TOKEN
          valueFrom:
            secretKeyRef: {name: hf-token, key: token, optional: true}
      ports:
        - {name: http, containerPort: 8000}
      readinessProbe:
        httpGet: {path: /health, port: 8000}
        periodSeconds: 5
      resources:
        limits: {nvidia.com/gpu: 1}
      volumeMounts:
        - {name: dshm, mountPath: /dev/shm}
  volumes:
    - name: dshm
      emptyDir: {medium: Memory, sizeLimit: 2Gi}
EOF

T0=$(date +%s)
log "Waiting for the container to start (first run pulls the ~10 GB image)"
kubectl -n "$NS" wait --for=jsonpath='{.status.phase}'=Running "pod/$POD" --timeout=20m
T1=$(date +%s)
log "Waiting for vLLM to be ready (model download + load + CUDA graphs)"
if ! kubectl -n "$NS" wait --for=condition=Ready "pod/$POD" --timeout=20m; then
  kubectl -n "$NS" logs "$POD" > "$OUT/vllm.log" 2>&1 || true
  echo "vLLM did not become ready. Last log lines (full log: $OUT/vllm.log):"
  tail -40 "$OUT/vllm.log"
  exit 1
fi
T2=$(date +%s)

kubectl -n "$NS" port-forward "pod/$POD" 18000:8000 >/dev/null 2>&1 &
PF_PID=$!
sleep 3

log "Chat request"
curl -s localhost:18000/v1/chat/completions -H 'Content-Type: application/json' \
  -d "{\"model\":\"${MODEL}\",\"messages\":[{\"role\":\"user\",\"content\":\"Say hi in five words.\"}],\"max_tokens\":20}" \
  | tee "$OUT/reply.json" | jq '{reply: .choices[0].message.content, usage: .usage}'

log "Metric names"
curl -s localhost:18000/metrics > "$OUT/metrics.txt"
grep -E '^vllm:' "$OUT/metrics.txt" | cut -d'{' -f1 | cut -d' ' -f1 | sort -u | tee "$OUT/metric-names.txt"
grep -E '^http_requests_total' "$OUT/metrics.txt" | head -3 || echo "(no http_requests_total yet)"

kubectl -n "$NS" logs "$POD" > "$OUT/vllm.log" 2>&1
log "Startup log highlights"
grep -iE 'vllm api server version|version [0-9]|attention backend|backend\b|quantiz|awq|marlin|kv cache|maximum concurrency|cuda graph|model loading took|weights took|startup complete' \
  "$OUT/vllm.log" | sed -E 's/^.{0,40}(INFO|WARNING)/\1/' | head -30 | tee "$OUT/highlights.txt"

{
  echo "model:            $MODEL"
  echo "image:            $IMAGE"
  echo "pull+start (s):   $((T1 - T0))"
  echo "load to ready (s): $((T2 - T1))"
  echo "total (s):        $((T2 - T0))"
} | tee "$OUT/summary.txt"
log "Saved to $OUT"