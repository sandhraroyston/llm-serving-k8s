#!/usr/bin/env bash
# Prepare the GPU VM (Ubuntu 24.04, g4dn.xlarge) in stages:
#   ./scripts/setup-node.sh drivers   # apt upgrade, headers, NVIDIA server driver  -> then: sudo reboot
#   ./scripts/setup-node.sh cluster   # NVIDIA container toolkit, k3s, kubeconfig, node label, Helm
#   ./scripts/setup-node.sh argocd    # Argo CD + Application health check, prints the admin password
#   ./scripts/setup-node.sh access    # NodePort for the Argo CD UI + prints the SSH tunnel command
#   ./scripts/setup-node.sh boot-cleanup  # systemd unit: delete UnexpectedAdmissionError pods after every boot
# Every stage is safe to re-run.
set -euo pipefail

K3S_VERSION="${K3S_VERSION:-}"                       # empty = latest k3s stable channel; e.g. v1.33.5+k3s1 to pin
ARGOCD_VERSION="${ARGOCD_VERSION:-stable}"           # "stable" or a tag, e.g. v3.2.1
NVIDIA_DRIVER_VERSION="${NVIDIA_DRIVER_VERSION:-}"   # empty = newest -server driver offered by ubuntu-drivers

log() { printf '\n\033[1;32m==> %s\033[0m\n' "$*"; }
die() { printf '\033[1;31mERROR: %s\033[0m\n' "$*" >&2; exit 1; }

drivers() {
  log "apt update + upgrade"
  sudo apt-get update
  sudo DEBIAN_FRONTEND=noninteractive apt-get -y -o Dpkg::Options::=--force-confold upgrade

  log "Base packages + kernel headers"
  sudo DEBIAN_FRONTEND=noninteractive apt-get install -y \
    ubuntu-drivers-common build-essential "linux-headers-$(uname -r)" linux-headers-aws \
    jq git curl ca-certificates gnupg

  local ver="$NVIDIA_DRIVER_VERSION"
  if [[ -z "$ver" ]]; then
    ver=$(ubuntu-drivers list --gpgpu 2>/dev/null \
          | grep -oE 'nvidia-driver-[0-9]+-server' | grep -oE '[0-9]+' | sort -n | tail -1 || true)
  fi
  [[ -n "$ver" ]] || die "ubuntu-drivers found no -server driver. Is this a GPU instance?"

  log "Installing nvidia-driver-${ver}-server (includes nvidia-smi)"
  sudo DEBIAN_FRONTEND=noninteractive apt-get install -y "nvidia-driver-${ver}-server"

  log "Done. Now run: sudo reboot   (reconnect after ~1 min, then: nvidia-smi)"
}

cluster() {
  nvidia-smi -L >/dev/null 2>&1 || die "nvidia-smi is not working: run the drivers stage and reboot first"

  log "NVIDIA Container Toolkit (must be installed BEFORE k3s so k3s registers the nvidia runtime)"
  curl -fsSL https://nvidia.github.io/libnvidia-container/gpgkey \
    | sudo gpg --dearmor --yes -o /usr/share/keyrings/nvidia-container-toolkit-keyring.gpg
  curl -fsSL https://nvidia.github.io/libnvidia-container/stable/deb/nvidia-container-toolkit.list \
    | sed 's#deb https://#deb [signed-by=/usr/share/keyrings/nvidia-container-toolkit-keyring.gpg] https://#g' \
    | sudo tee /etc/apt/sources.list.d/nvidia-container-toolkit.list >/dev/null
  sudo apt-get update
  sudo DEBIAN_FRONTEND=noninteractive apt-get install -y nvidia-container-toolkit
  nvidia-ctk --version | head -1

  log "k3s (traefik disabled: UIs are reached with port-forward, saves RAM)"
  curl -sfL https://get.k3s.io | INSTALL_K3S_VERSION="$K3S_VERSION" INSTALL_K3S_CHANNEL=stable \
    sh -s - --write-kubeconfig-mode 644 --disable traefik

  log "kubeconfig for user $(whoami)"
  mkdir -p "$HOME/.kube"
  cp /etc/rancher/k3s/k3s.yaml "$HOME/.kube/config"
  chmod 600 "$HOME/.kube/config"
  grep -q 'export KUBECONFIG=' "$HOME/.bashrc" || echo 'export KUBECONFIG=$HOME/.kube/config' >> "$HOME/.bashrc"
  export KUBECONFIG="$HOME/.kube/config"
  # the node object appears a few seconds after k3s starts; wait for it before waiting for Ready
  for _ in $(seq 1 60); do kubectl get nodes --no-headers 2>/dev/null | grep -q . && break; sleep 3; done
  kubectl wait --for=condition=Ready node --all --timeout=180s

  log "RuntimeClass nvidia"
  for _ in $(seq 1 12); do kubectl get runtimeclass nvidia >/dev/null 2>&1 && break; sleep 5; done
  if ! kubectl get runtimeclass nvidia >/dev/null 2>&1; then
    log "RuntimeClass missing, restarting k3s once"
    sudo systemctl restart k3s; sleep 30
  fi
  kubectl get runtimeclass nvidia \
    || die "no nvidia RuntimeClass. Check: sudo grep -i nvidia /var/lib/rancher/k3s/agent/etc/containerd/config.toml"

  log "Node label for the NVIDIA device plugin (its default affinity needs it; no NFD/GFD here)"
  kubectl label nodes --all nvidia.com/gpu.present=true --overwrite

  log "Helm"
  command -v helm >/dev/null || curl -fsSL https://raw.githubusercontent.com/helm/helm/main/scripts/get-helm-3 | bash

  log "Versions"
  k3s --version | head -1
  helm version --short
  echo "k3s service at boot: $(systemctl is-enabled k3s)"
  kubectl get nodes -o wide
  kubectl get storageclass
}

argocd() {
  export KUBECONFIG="${KUBECONFIG:-$HOME/.kube/config}"
  log "Argo CD (${ARGOCD_VERSION}), server-side apply because the CRDs are large"
  kubectl get ns argocd >/dev/null 2>&1 || kubectl create namespace argocd
  kubectl apply -n argocd --server-side --force-conflicts \
    -f "https://raw.githubusercontent.com/argoproj/argo-cd/${ARGOCD_VERSION}/manifests/install.yaml"

  log "Health check for Application resources (sync waves then wait for child apps to be Healthy)"
  kubectl -n argocd patch configmap argocd-cm --type merge -p "$(cat <<'EOF'
data:
  resource.customizations.health.argoproj.io_Application: |
    hs = {}
    hs.status = "Progressing"
    hs.message = ""
    if obj.status ~= nil and obj.status.health ~= nil then
      hs.status = obj.status.health.status
      if obj.status.health.message ~= nil then
        hs.message = obj.status.health.message
      end
    end
    return hs
EOF
)"

  log "Waiting for Argo CD to be ready"
  kubectl -n argocd rollout status deploy/argocd-server --timeout=300s
  kubectl -n argocd rollout status deploy/argocd-repo-server --timeout=300s
  kubectl -n argocd rollout status statefulset/argocd-application-controller --timeout=300s

  echo "Argo CD image: $(kubectl -n argocd get deploy argocd-server -o jsonpath='{.spec.template.spec.containers[0].image}')"
  printf 'Admin password (user: admin): '
  kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d; echo
  access
  log "Next: kubectl apply -f argocd/root.yaml"
}

access() {
  export KUBECONFIG="${KUBECONFIG:-$HOME/.kube/config}"
  log "Argo CD UI on a fixed NodePort (30443). Grafana 30300 / Prometheus 30090 come from the kps values."
  # Strategic merge: the ports list is merged by port number, so only the https port gets the fixed nodePort.
  kubectl -n argocd patch svc argocd-server \
    -p '{"spec":{"type":"NodePort","ports":[{"port":443,"nodePort":30443}]}}'

  local node_ip
  node_ip=$(kubectl get nodes -o jsonpath='{.items[0].status.addresses[?(@.type=="InternalIP")].address}')
  log "NodePorts (reachable only through SSH; the security group opens 22 only)"
  kubectl get svc -A -o wide | awk 'NR==1 || /NodePort/'
  cat <<EOT

On the LAPTOP (WSL), open the tunnel:
  NODE_IP=${node_ip} ./scripts/tunnel.sh llm-gpu
Then in the Windows browser:
  Argo CD     https://localhost:8080   (user admin)
  Grafana     http://localhost:3000    (user admin)
  Prometheus  http://localhost:9090
EOT
}

boot_cleanup() {
  # systemd unit that deletes UnexpectedAdmissionError pods after every boot (scripts/boot-cleanup.sh).
  local src
  src="$(cd "$(dirname "$0")" && pwd)/boot-cleanup.sh"
  [[ -f "$src" ]] || die "$src not found"
  log "Installing $src as /usr/local/bin/llm-boot-cleanup + systemd unit llm-boot-cleanup.service"
  sudo install -m 0755 "$src" /usr/local/bin/llm-boot-cleanup
  sudo tee /etc/systemd/system/llm-boot-cleanup.service >/dev/null <<'UNIT'
[Unit]
Description=Delete pods left in UnexpectedAdmissionError after boot (llm-serving-k8s)
After=k3s.service
Wants=k3s.service

[Service]
# simple, not oneshot: runs ~10 min in the background without holding up the boot (multi-user.target)
Type=simple
Environment=KUBECONFIG=/etc/rancher/k3s/k3s.yaml
ExecStart=/usr/local/bin/llm-boot-cleanup

[Install]
WantedBy=multi-user.target
UNIT
  sudo systemctl daemon-reload
  sudo systemctl enable llm-boot-cleanup.service
  echo "llm-boot-cleanup at boot: $(systemctl is-enabled llm-boot-cleanup.service)"
  log "One pass now (leftovers from this boot)"
  sudo KUBECONFIG=/etc/rancher/k3s/k3s.yaml /usr/local/bin/llm-boot-cleanup --once
  echo "Logs after the next boot: journalctl -u llm-boot-cleanup -b"
}

case "${1:-}" in
  drivers) drivers ;;
  cluster) cluster ;;
  argocd)  argocd ;;
  access)  access ;;
  boot-cleanup) boot_cleanup ;;
  *) echo "Usage: $0 drivers|cluster|argocd|access|boot-cleanup"; exit 1 ;;
esac