#!/usr/bin/env bash
# VM: run vLLM with one values overlay from the chart (Phase 6 before/after tests), then go back to the baseline.
#   ./scripts/overlay.sh list          # overlays in this checkout (charts/vllm/values-<name>.yaml)
#   ./scripts/overlay.sh on <name>     # vLLM = values.yaml + values-<name>.yaml (also switches from one overlay to another)
#   ./scripts/overlay.sh off           # back to values.yaml as in Git
#   ./scripts/overlay.sh status
# How: the root app owns the vllm Application and has selfHeal, so a manual change to it is reverted within seconds.
# "on" turns auto-sync off on ROOT only and adds the overlay to the vllm Application's valueFiles. Argo CD still renders
# the chart from GitHub main and still self-heals vLLM itself. "off" restores both. No branch per overlay needed.
# The overlay file must be pushed to main first. vLLM restarts once per switch (Recreate).
# Don't run obs-check.sh alert-test or timeslice.sh while an overlay is on (both change the same Applications).
# Exit code 1 = the new pod crashed or didn't become Ready. Output also goes to ~/obs/overlay-<name>-<timestamp>.log
set -euo pipefail
cd "$(dirname "$0")/.."

NS=llm
APP=vllm
CHART=charts/vllm
CMD="${1:-status}"
NAME="${2:-}"
TIMEOUT_S="${TIMEOUT_S:-900}"
mkdir -p "$HOME/obs"
exec > >(tee -a "$HOME/obs/overlay-${NAME:-$CMD}-$(date +%Y%m%d-%H%M%S).log") 2>&1
ts()  { date +%H:%M:%S; }
die() { echo "ERROR: $*"; exit 1; }
for c in jq kubectl helm git; do command -v "$c" >/dev/null || die "missing: $c"; done

root_rev()    { kubectl -n argocd get application root -o jsonpath='{.spec.source.targetRevision}'; }
root_auto()   { kubectl -n argocd get application root -o json | jq -r 'if .spec.syncPolicy.automated then "on" else "off" end'; }
value_files() { kubectl -n argocd get application "$APP" -o json | jq -r '.spec.source.helm.valueFiles | join(" + ")'; }
app_state()   { kubectl -n argocd get application "$APP" -o jsonpath='{.status.sync.status}/{.status.health.status}'; }
refresh()     { kubectl -n argocd annotate application "$1" argocd.argoproj.io/refresh=hard --overwrite >/dev/null; }
newest_pod()  { kubectl -n "$NS" get pods -l app.kubernetes.io/instance="$APP" --sort-by=.metadata.creationTimestamp -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' | tail -n 1; }

list() {
  local f n
  for f in "$CHART"/values-*.yaml; do
    n=$(basename "$f" .yaml); n=${n#values-}
    [[ "$n" == timeslice ]] && continue        # needs the device-plugin change too: scripts/timeslice.sh
    printf '  %-16s %s\n' "$n" "$(head -1 "$f" | sed 's/^# *//')"
  done
}

status() {
  echo "root: revision $(root_rev), auto-sync $(root_auto)   (off = an overlay is on)"
  echo "vllm: $(value_files)   $(app_state)"
  kubectl -n "$NS" get pods -l app.kubernetes.io/instance="$APP"
  echo "args: $(kubectl -n "$NS" get deploy "$APP" -o json | jq -r '.spec.template.spec.containers[0].args | join(" ")')"
}

pod_spec() { jq -cS '(.spec.template.spec // .spec).containers[0] | {args, env: (.env | map({name, value}))}'; }   # Deployment or Pod JSON

expected_spec() {  # expected_spec <values file ...>: render the chart here, to know when the switch has rolled out
  local f a=()
  for f in "$@"; do a+=(-f "$CHART/$f"); done
  helm template "$APP" "$CHART" -n "$NS" -s templates/deployment.yaml "${a[@]}" |
    kubectl create --dry-run=client -o json -f - | pod_spec
}

apply() {  # apply <values file ...>
  local want files t0 last="" now dep pod podjson restarts ready=""
  want=$(expected_spec "$@")
  files=$(printf '%s\n' "$@" | jq -R . | jq -sc .)
  echo "[$(ts)] vllm valueFiles: $(value_files) -> $*"
  kubectl -n argocd patch application "$APP" --type merge -p "{\"spec\":{\"source\":{\"helm\":{\"valueFiles\":$files}}}}" >/dev/null
  refresh "$APP"
  t0=$(date +%s)
  while :; do
    dep=$(kubectl -n "$NS" get deploy "$APP" -o json)
    pod=$(newest_pod)
    restarts=0
    podjson=$(kubectl -n "$NS" get pod "$pod" -o json 2>/dev/null || true)
    # only a pod with the new settings counts: right after the switch the newest pod can still be the old one
    if [[ -n "$podjson" && "$(pod_spec <<<"$podjson")" == "$want" ]]; then
      restarts=$(jq -r '.status.containerStatuses[0].restartCount // 0' <<<"$podjson")
    fi
    now="app=$(app_state) pod=${pod:-none} restarts=$restarts"
    if [[ "$(pod_spec <<<"$dep")" == "$want" ]]; then
      now+=" spec=new"
      if jq -e '.status.observedGeneration == .metadata.generation and (.status.updatedReplicas // 0) >= 1
                and (.status.readyReplicas // 0) >= 1 and (.status.unavailableReplicas // 0) == 0' <<<"$dep" >/dev/null; then ready=yes; fi
    else
      now+=" spec=old"
    fi
    [[ "$now" != "$last" ]] && echo "[$(ts)] +$(( $(date +%s) - t0 ))s $now" && last="$now"
    [[ -n "$ready" ]] && { echo "[$(ts)] +$(( $(date +%s) - t0 ))s Ready"; break; }
    if (( restarts >= 2 )); then
      echo; echo "pod $pod keeps crashing. Last errors of the previous container:"
      kubectl -n "$NS" logs "$pod" -c vllm --previous 2>/dev/null | grep -E 'Error|ERROR|error:' | tail -15 || true
      echo "Full log: kubectl -n $NS logs $pod -c vllm --previous    Back to the baseline: $0 off"
      return 1
    fi
    if (( $(date +%s) - t0 > TIMEOUT_S )); then echo "not Ready after ${TIMEOUT_S}s: kubectl -n $NS describe pod $pod"; return 1; fi
    sleep 5
  done

  echo; echo "start: $(( $(date -d "$(kubectl -n "$NS" get pod "$pod" -o jsonpath='{.status.conditions[?(@.type=="Ready")].lastTransitionTime}')" +%s) \
                    - $(date -d "$(kubectl -n "$NS" get pod "$pod" -o jsonpath='{.metadata.creationTimestamp}')" +%s) )) s (pod created -> Ready), restarts $restarts"
  kubectl -n "$NS" logs "$pod" -c vllm 2>/dev/null |
    grep -iE 'KV cache size|Maximum concurrency|Asynchronous scheduling|speculative|draft|Model loading took' |
    sed 's/^.*\(INFO\|WARNING\|ERROR\)/\1/' | cut -c1-220 | head -15 || true
}

case "$CMD" in
  list)   list ;;
  status) status ;;
  on)
    [[ "$NAME" =~ ^[a-z0-9][a-z0-9-]*$ ]] || { echo "usage: $0 on <name>"; list; exit 1; }
    [[ "$NAME" != timeslice ]] || die "timeslice also changes the device plugin: use ./scripts/timeslice.sh on"
    f="values-$NAME.yaml"
    [[ -f "$CHART/$f" ]] || { echo "no $CHART/$f. Overlays:"; list; exit 1; }
    [[ "$(root_rev)" == main ]] || die "root app is on '$(root_rev)': run ./scripts/timeslice.sh off first"
    # Argo CD renders GitHub main, this script renders the checkout: they must be the same
    git fetch -q origin main
    git diff --quiet origin/main -- "$CHART" || die "$CHART differs from GitHub main: git pull --ff-only (or push the change first)"
    git ls-files --error-unmatch "$CHART/$f" >/dev/null 2>&1 || die "$CHART/$f is not committed"
    echo "[$(ts)] root auto-sync OFF (until: $0 off)"
    kubectl -n argocd patch application root --type merge -p '{"spec":{"syncPolicy":{"automated":null}}}' >/dev/null
    apply values.yaml "$f"
    echo; status
    ;;
  off)
    rc=0; apply values.yaml || rc=$?
    echo "[$(ts)] root auto-sync ON"
    kubectl -n argocd patch application root --type merge -p '{"spec":{"syncPolicy":{"automated":{"prune":true,"selfHeal":true}}}}' >/dev/null
    refresh root
    echo; status
    exit "$rc"
    ;;
  *) echo "Usage: $0 list | on <name> | off | status"; exit 1 ;;
esac