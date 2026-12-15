#!/usr/bin/env bash
# VM: create the Secrets that must never be in Git (ADR-11). Values are read with hidden input and piped to
# kubectl: never written to disk, never on a command line (not visible in `ps` or the shell history).
#   ./scripts/create-secrets.sh            both (default: all)
#   ./scripts/create-secrets.sh hf         hf-token      in llm         (key token): gated Llama download
#   ./scripts/create-secrets.sh grafana    grafana-admin in monitoring  (keys admin-user, admin-password)
# An existing Secret is kept (nothing asked); FORCE=1 replaces it.
# grafana-admin is used through grafana.admin.existingSecret (platform/kube-prometheus-stack/values.yaml).
# Without it, the Grafana chart makes up a random password at every Argo CD render (Helm `lookup` doesn't
# work under Argo CD), so the password changed after VM starts. Until this Secret exists, the Grafana pod
# waits in CreateContainerConfigError, then starts by itself once the Secret is there.
# The Secret gets no app.kubernetes.io/instance label: Argo CD tracks resources by that label and would
# prune it as part of the kps app.
set -euo pipefail

WHAT="${1:-all}"
case "$WHAT" in hf|grafana|all) ;; *) echo "usage: $0 [hf|grafana|all]" >&2; exit 2;; esac

exists() { kubectl -n "$1" get secret "$2" >/dev/null 2>&1; }
ensure_ns() { kubectl get namespace "$1" >/dev/null 2>&1 || kubectl create namespace "$1"; }

hf() {
  local ns="${HF_NS:-llm}"
  ensure_ns "$ns"
  if exists "$ns" hf-token && [[ -z "${FORCE:-}" ]]; then
    echo "hf-token exists in $ns: kept (FORCE=1 to replace)"; return
  fi
  local tok
  read -r -s -p "Hugging Face read token: " tok; echo
  [[ -n "$tok" ]] || { echo "Empty token, aborting." >&2; exit 1; }
  [[ "$tok" == hf_* ]] || echo "Warning: token doesn't start with hf_; continuing anyway."
  printf '%s' "$tok" \
    | kubectl -n "$ns" create secret generic hf-token --from-file=token=/dev/stdin \
        --dry-run=client -o yaml \
    | kubectl apply -f -
  unset tok
  kubectl -n "$ns" get secret hf-token
}

grafana() {
  local ns="${GRAFANA_NS:-monitoring}" user="${GRAFANA_USER:-admin}"
  ensure_ns "$ns"
  if exists "$ns" grafana-admin && [[ -z "${FORCE:-}" ]]; then
    echo "grafana-admin exists in $ns: kept (FORCE=1 to replace)"; return
  fi
  local pw pw2
  read -r -s -p "New Grafana admin password (min 12 characters, user '$user'): " pw; echo
  (( ${#pw} >= 12 )) || { echo "Too short (${#pw} characters), aborting." >&2; exit 1; }
  read -r -s -p "Repeat: " pw2; echo
  [[ "$pw" == "$pw2" ]] || { echo "Passwords differ, aborting." >&2; exit 1; }
  # The username comes from a literal (not secret); the password from stdin.
  printf '%s' "$pw" \
    | kubectl -n "$ns" create secret generic grafana-admin \
        --from-literal=admin-user="$user" --from-file=admin-password=/dev/stdin \
        --dry-run=client -o yaml \
    | kubectl apply -f -
  unset pw pw2
  kubectl -n "$ns" get secret grafana-admin
  # The pod reads the password from env at start (no persistence: Grafana's DB is rebuilt at every start),
  # and with existingSecret there is no checksum annotation, so restart it to pick up a new value.
  if kubectl -n "$ns" get deploy kps-grafana >/dev/null 2>&1; then
    kubectl -n "$ns" rollout restart deploy/kps-grafana
    kubectl -n "$ns" rollout status deploy/kps-grafana --timeout=180s || true
  fi
}

[[ "$WHAT" == hf || "$WHAT" == all ]] && hf
[[ "$WHAT" == grafana || "$WHAT" == all ]] && grafana
exit 0