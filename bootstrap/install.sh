#!/usr/bin/env bash
set -euo pipefail

ARGOCD_VERSION="${ARGOCD_VERSION:-v2.13.1}"

GITHUB_TOKEN="${GITHUB_TOKEN:-}"
GITHUB_USER="${GITHUB_USER:-git}"
REPO_URL="${REPO_URL:-https://github.com/cloudnathan5/inference-reliability-platform.git}"
HF_TOKEN="${HF_TOKEN:-}"
VLLM_API_KEY="${VLLM_API_KEY:-$(head -c 32 /dev/urandom | base64 | tr -d '/+=' | head -c 32)}"

if [[ -z "${GITHUB_TOKEN}" ]]; then
  echo "GITHUB_TOKEN not set — export it and re-run" >&2
  exit 1
fi
if [[ -z "${HF_TOKEN}" ]]; then
  echo "HF_TOKEN not set — export it and re-run" >&2
  exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# The envoy-gateway chart installs Gateway API v1.2.1 experimental CRDs.
# k3s v1.37+ (packaged component gateway-api-crd) and older k3s Traefik
# install v1.7+ standard CRDs plus an admission policy that blocks them,
# and envoy-gateway then never syncs. Fail now instead of 20 minutes in.
if kubectl get validatingadmissionpolicy safe-upgrades.gateway.networking.k8s.io >/dev/null 2>&1; then
  cat >&2 <<'MSG'
Gateway API CRDs from the cluster distribution are installed (found
ValidatingAdmissionPolicy safe-upgrades.gateway.networking.k8s.io).
This platform installs its own (v1.2.1 experimental, via envoy-gateway).
On k3s: reinstall with --disable=traefik --disable=gateway-api-crd, then
remove the policy and CRDs — see docs/08-gateway-envoy.md "Gateway API CRDs".
MSG
  exit 1
fi

kubectl apply -f "${SCRIPT_DIR}/namespace.yaml"
kubectl apply -n argocd \
  -f "https://raw.githubusercontent.com/argoproj/argo-cd/${ARGOCD_VERSION}/manifests/install.yaml"

kubectl -n argocd rollout status deploy/argocd-server --timeout=5m

kubectl -n argocd patch configmap argocd-cmd-params-cm \
  --type merge -p '{"data":{"controller.diff.server.side":"true","server.insecure":"true","server.rootpath":"/argocd"}}'
kubectl -n argocd patch configmap argocd-cm \
  --type merge -p '{"data":{"timeout.reconciliation":"30s"}}'
kubectl -n argocd rollout restart deploy/argocd-server
kubectl -n argocd rollout restart statefulset/argocd-application-controller

kubectl -n argocd apply -f - <<EOF
apiVersion: v1
kind: Secret
metadata:
  name: repo-inference-reliability-platform
  namespace: argocd
  labels:
    argocd.argoproj.io/secret-type: repository
type: Opaque
stringData:
  type: git
  url: ${REPO_URL}
  username: ${GITHUB_USER}
  password: ${GITHUB_TOKEN}
EOF

# ── GPU count → ArgoCD cluster label ────────────────────────────────────
# apps/llama.yaml is an ApplicationSet whose cluster generator reads
# irp.io/gpu-count and hands it to the chart as nodeGpus (replica ceiling
# and update strategy are derived from it). Detect on the host: the device
# plugin isn't running yet, so node allocatable is usually empty this early.
# Override with GPU_COUNT=N.
detect_gpu_count() {
  local n=""
  if command -v nvidia-smi >/dev/null 2>&1; then
    # Physical GPUs only (MIG instances are indented and don't start with "GPU ").
    n="$(nvidia-smi -L 2>/dev/null | grep -c '^GPU ' || true)"
  fi
  if [[ -z "${n}" || "${n}" == "0" ]]; then
    n="$(kubectl get nodes -o jsonpath='{range .items[*]}{.status.allocatable.nvidia\.com/gpu}{"\n"}{end}' 2>/dev/null \
      | sort -n | tail -1 || true)"
  fi
  echo "${n:-1}"
}
GPU_COUNT="${GPU_COUNT:-$(detect_gpu_count)}"
if ! [[ "${GPU_COUNT}" =~ ^[1-9][0-9]*$ ]]; then
  echo "GPU_COUNT='${GPU_COUNT}' is not a positive integer" >&2
  exit 1
fi
echo "GPUs on this node: ${GPU_COUNT}"

# Declaring in-cluster explicitly is how ArgoCD lets you label it; with no
# credentials in config it keeps using the controller's service account.
kubectl -n argocd apply -f - <<EOF
apiVersion: v1
kind: Secret
metadata:
  name: in-cluster
  namespace: argocd
  labels:
    argocd.argoproj.io/secret-type: cluster
    irp.io/gpu-count: "${GPU_COUNT}"
type: Opaque
stringData:
  name: in-cluster
  server: https://kubernetes.default.svc
  config: '{"tlsClientConfig":{"insecure":false}}'
EOF

kubectl apply -f "${SCRIPT_DIR}/root-app.yaml"

echo "waiting for vault-0 to come up (root app must sync the vault Application first)..."
until kubectl -n vault get statefulset vault >/dev/null 2>&1; do sleep 5; done
# The vault chart's StatefulSet uses updateStrategy OnDelete, which
# `kubectl rollout status` rejects; wait on the pod's Ready condition instead.
until kubectl -n vault get pod vault-0 >/dev/null 2>&1; do sleep 5; done
kubectl -n vault wait --for=condition=Ready pod/vault-0 --timeout=10m

echo "waiting for ExternalSecret CRDs to be registered..."
until kubectl get crd externalsecrets.external-secrets.io >/dev/null 2>&1; do sleep 5; done

echo "waiting for ExternalSecret objects to appear (secrets app sync)..."
until kubectl -n llama  get externalsecret hf-token              >/dev/null 2>&1 \
   && kubectl -n argocd get externalsecret repo-inference-reliability-platform >/dev/null 2>&1; do
  sleep 5
done

VLLM_API_KEY="${VLLM_API_KEY}" GITHUB_TOKEN="${GITHUB_TOKEN}" GITHUB_USER="${GITHUB_USER}" \
  REPO_URL="${REPO_URL}" HF_TOKEN="${HF_TOKEN}" \
  "${SCRIPT_DIR}/seed-vault.sh"

echo
echo "argocd ${ARGOCD_VERSION} up. seeded vault. ESO reconciling. nodeGpus=${GPU_COUNT}."
echo "admin password:"
kubectl -n argocd get secret argocd-initial-admin-secret \
  -o jsonpath='{.data.password}' | base64 -d && echo
