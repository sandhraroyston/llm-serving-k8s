#!/usr/bin/env bash
# Laptop (WSL): ./scripts/tunnel.sh [ssh-host]        default ssh-host: llm-gpu (from ~/.ssh/config)
# Opens SSH tunnels straight to the cluster's NodePorts (no kubectl port-forward). Ctrl-C closes them.
#   Argo CD     https://localhost:8080  -> node:30443
#   Grafana     http://localhost:3000   -> node:30300
#   Prometheus  http://localhost:9090   -> node:30090
# NODE_IP = the VM's private IP (stays the same across stop/start). `./scripts/setup-node.sh access` prints it.
set -euo pipefail
HOST="${1:-llm-gpu}"
NODE_IP="${NODE_IP:-172.31.11.74}"

echo "Tunnels via ${HOST} to ${NODE_IP}: Argo CD https://localhost:8080 · Grafana http://localhost:3000 · Prometheus http://localhost:9090"
echo "Ctrl-C to close."
exec ssh -N -o ServerAliveInterval=60 -o ExitOnForwardFailure=yes \
  -L 8080:"${NODE_IP}":30443 \
  -L 3000:"${NODE_IP}":30300 \
  -L 9090:"${NODE_IP}":30090 \
  "$HOST"