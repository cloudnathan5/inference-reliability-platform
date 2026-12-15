#!/usr/bin/env bash
# Prepare a fresh GPU host (Ubuntu, NVIDIA driver installed) for install.sh:
# k3s without Traefik / bundled Gateway API CRDs, helm, kubeconfig, and the
# NVIDIA container toolkit in the mode this platform expects.
#
# Idempotent: safe to re-run. Only restarts k3s when its config changed.
# Usage: ./bootstrap/host-prep.sh
set -euo pipefail

K3S_EXEC="--disable=traefik --disable=gateway-api-crd"

step() { printf '\n\033[1m==> %s\033[0m\n' "$*"; }
ok()   { printf '    \033[32mok\033[0m  %s\n' "$*"; }
warn() { printf '    \033[33m!!\033[0m  %s\n' "$*"; }
die()  { printf '    \033[31mFAIL\033[0m %s\n' "$*" >&2; exit 1; }

step "NVIDIA driver"
command -v nvidia-smi >/dev/null || die "nvidia-smi not found: install the NVIDIA driver first"
nvidia-smi -L | sed 's/^/    /'
GPUS=$(nvidia-smi -L | grep -c '^GPU ' || true)
ok "${GPUS} GPU(s) visible"

step "microk8s"
if snap list microk8s >/dev/null 2>&1 && snap services microk8s 2>/dev/null | grep -q ' active'; then
  warn "microk8s is running; it holds ports k3s needs. Disabling it."
  sudo snap disable microk8s
  warn "Reboot to clear its network interfaces, then re-run this script:"
  echo "        sudo reboot"
  exit 2
fi
ok "not running"

step "inotify limits"
# Ubuntu's default of 128 inotify instances runs out with this many pods;
# the NVIDIA device plugin then crash-loops with "failed to create FS
# watcher ... too many open files" and the node advertises 0 GPUs.
cur_inst=$(sysctl -n fs.inotify.max_user_instances); cur_watch=$(sysctl -n fs.inotify.max_user_watches)
want_inst=$(( cur_inst > 8192 ? cur_inst : 8192 )); want_watch=$(( cur_watch > 524288 ? cur_watch : 524288 ))
if (( cur_inst < want_inst || cur_watch < want_watch )); then
  printf 'fs.inotify.max_user_instances = %s\nfs.inotify.max_user_watches = %s\n' "$want_inst" "$want_watch" \
    | sudo tee /etc/sysctl.d/99-inotify.conf >/dev/null
  sudo sysctl -q --system
fi
ok "max_user_instances=$(sysctl -n fs.inotify.max_user_instances) max_user_watches=$(sysctl -n fs.inotify.max_user_watches)"

step "k3s"
restart_k3s=0
if ! command -v k3s >/dev/null; then
  curl -sfL https://get.k3s.io | INSTALL_K3S_EXEC="${K3S_EXEC}" sh -
  ok "installed $(k3s --version | awk 'NR==1{print $3}')"
elif ! grep -q 'gateway-api-crd' /etc/systemd/system/k3s.service 2>/dev/null; then
  ver=$(k3s --version | awk 'NR==1{print $3}')
  warn "k3s ${ver} installed without ${K3S_EXEC}; reinstalling same version with them"
  curl -sfL https://get.k3s.io | INSTALL_K3S_VERSION="${ver}" INSTALL_K3S_EXEC="${K3S_EXEC}" sh -
else
  ok "$(k3s --version | awk 'NR==1{print $3}') with ${K3S_EXEC}"
fi

step "helm"
if ! command -v helm >/dev/null; then
  curl -fsSL https://raw.githubusercontent.com/helm/helm/main/scripts/get-helm-3 | bash
fi
ok "$(helm version --short)"

step "kubeconfig"
mkdir -p ~/.kube
sudo cp /etc/rancher/k3s/k3s.yaml ~/.kube/config
sudo chown "$(id -u):$(id -g)" ~/.kube/config
chmod 600 ~/.kube/config
export KUBECONFIG=~/.kube/config
grep -q 'KUBECONFIG=~/.kube/config' ~/.bashrc 2>/dev/null || echo 'export KUBECONFIG=~/.kube/config' >> ~/.bashrc
ok "$HOME/.kube/config (open a new shell or: export KUBECONFIG=$HOME/.kube/config)"

step "NVIDIA container toolkit"
if ! command -v nvidia-ctk >/dev/null; then
  curl -fsSL https://nvidia.github.io/libnvidia-container/gpgkey | \
    sudo gpg --batch --yes --dearmor -o /usr/share/keyrings/nvidia-container-toolkit-keyring.gpg
  curl -s -L https://nvidia.github.io/libnvidia-container/stable/deb/nvidia-container-toolkit.list | \
    sed 's#deb https://#deb [signed-by=/usr/share/keyrings/nvidia-container-toolkit-keyring.gpg] https://#g' | \
    sudo tee /etc/apt/sources.list.d/nvidia-container-toolkit.list >/dev/null
  sudo apt-get update -qq && sudo apt-get install -y -qq nvidia-container-toolkit
fi
ok "$(nvidia-ctk --version | head -1)"

# Legacy mode + volume-mount device discovery (see README "Host prep").
configure_runtime() {
  local cfg="$1" before after
  before=$(sudo md5sum "$cfg" 2>/dev/null || true)
  sudo nvidia-ctk config --in-place --config "$cfg" \
    --set nvidia-container-runtime.mode=legacy \
    --set accept-nvidia-visible-devices-as-volume-mounts=true \
    --set accept-nvidia-visible-devices-envvar-when-unprivileged=false
  after=$(sudo md5sum "$cfg" 2>/dev/null || true)
  if [[ "$before" != "$after" ]]; then restart_k3s=1; ok "updated $cfg"; else ok "unchanged $cfg"; fi
}
configure_runtime /etc/nvidia-container-runtime/config.toml
# A toolkit left by a previous GPU Operator install takes precedence in k3s.
leftover=/usr/local/nvidia/toolkit/.config/nvidia-container-runtime/config.toml
if sudo test -f "$leftover"; then
  warn "found leftover toolkit in /usr/local/nvidia/toolkit; configuring it too"
  configure_runtime "$leftover"
fi

if (( restart_k3s )); then
  step "Restarting k3s (runtime config changed)"
  sudo systemctl restart k3s
fi

step "Waiting for the node"
for _ in $(seq 60); do
  kubectl get nodes >/dev/null 2>&1 && break; sleep 5
done
kubectl wait --for=condition=Ready node --all --timeout=300s >/dev/null || die "node not Ready"
kubectl get nodes | sed 's/^/    /'
if sudo grep -A4 nvidia /var/lib/rancher/k3s/agent/etc/containerd/config.toml 2>/dev/null | grep -qi binaryname; then
  ok "k3s registered the nvidia runtime"
else
  warn "nvidia runtime not in k3s containerd config yet (check after a k3s restart)"
fi

if kubectl get validatingadmissionpolicy safe-upgrades.gateway.networking.k8s.io >/dev/null 2>&1; then
  warn "Gateway API admission policy from k3s is present: install.sh will refuse to run."
  warn "Repair steps: docs/08-gateway-envoy.md, section \"Gateway API CRDs\"."
  exit 1
fi

cat <<EOF

Host ready (${GPUS} GPU(s)). Next:
  export KUBECONFIG=~/.kube/config
  export GITHUB_TOKEN=... HF_TOKEN=...
  ./bootstrap/install.sh
  ./bootstrap/verify.sh            # add --rollout on 2+ GPUs
EOF
