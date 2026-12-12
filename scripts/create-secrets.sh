#!/usr/bin/env bash
# Create the Hugging Face token Secret (hf-token, key "token") in namespace llm.
# The token is read with hidden input and piped to kubectl: never written to disk or shown in `ps`.
set -euo pipefail
NS="${NS:-llm}"

kubectl get namespace "$NS" >/dev/null 2>&1 || kubectl create namespace "$NS"

read -r -s -p "Hugging Face read token: " HF_TOKEN; echo
[[ -n "$HF_TOKEN" ]] || { echo "Empty token, aborting."; exit 1; }
[[ "$HF_TOKEN" == hf_* ]] || echo "Warning: token doesn't start with hf_; continuing anyway."

printf '%s' "$HF_TOKEN" \
  | kubectl -n "$NS" create secret generic hf-token --from-file=token=/dev/stdin \
      --dry-run=client -o yaml \
  | kubectl apply -f -
unset HF_TOKEN

kubectl -n "$NS" get secret hf-token