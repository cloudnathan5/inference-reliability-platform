#!/usr/bin/env bash
# End-to-end check of a bootstrapped install: GPU detection and sizing,
# ArgoCD, DCGM metrics, alerts, dashboards, inference through the gateway,
# and (with --rollout, 2+ GPUs) a zero-downtime rolling update.
#
# Usage: ./bootstrap/verify.sh [--rollout] [--wait MINUTES] [--gpus N]
#   --rollout   also restart the vLLM Deployment under load and measure
#               failed requests and cut-off streams (takes ~10-20 min)
#   --wait      how long to wait for ArgoCD to settle (default 45)
#   --gpus      expected GPU count (default: nvidia-smi -L)
# Env: GATEWAY (default http://localhost:8080), GRAFANA_AUTH (admin:admin)
set -uo pipefail

ROLLOUT=0; WAIT_MIN=45; GPUS=""
while (($#)); do
  case "$1" in
    --rollout) ROLLOUT=1 ;;
    --wait) WAIT_MIN="$2"; shift ;;
    --gpus) GPUS="$2"; shift ;;
    -h|--help) sed -n '2,12p' "$0"; exit 0 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
  shift
done
GATEWAY="${GATEWAY:-http://localhost:8080}"
GRAFANA_AUTH="${GRAFANA_AUTH:-admin:admin}"
NS=llama; DEPLOY=llama-llama-8b

PASS=0; FAIL=0; WARN=0
step() { printf '\n\033[1m== %s\033[0m\n' "$*"; }
pass() { printf '  \033[32mPASS\033[0m %s\n' "$*"; PASS=$((PASS+1)); }
fail() { printf '  \033[31mFAIL\033[0m %s\n' "$*"; FAIL=$((FAIL+1)); }
warn() { printf '  \033[33mWARN\033[0m %s\n' "$*"; WARN=$((WARN+1)); }
info() { printf '       %s\n' "$*"; }
check() { local d="$1"; shift; if "$@" >/dev/null 2>&1; then pass "$d"; else fail "$d"; fi; }

for bin in kubectl curl python3; do
  command -v "$bin" >/dev/null || { echo "missing: $bin" >&2; exit 2; }
done
kubectl get nodes >/dev/null 2>&1 || { echo "kubectl can't reach the cluster (export KUBECONFIG=~/.kube/config?)" >&2; exit 2; }

# --- helpers ---------------------------------------------------------------
urlenc() { python3 -c 'import sys,urllib.parse;print(urllib.parse.quote(sys.argv[1]))' "$1"; }
prom_raw() {  # $1 = API path incl. query string
  kubectl get --raw "/api/v1/namespaces/monitoring/services/prometheus-operated:9090/proxy$1" 2>/dev/null
}
# Scalar value of an instant query ("" if no result).
promq() {
  prom_raw "/api/v1/query?query=$(urlenc "$1")" | python3 -c '
import sys,json
try: r=json.load(sys.stdin)["data"]["result"]
except Exception: r=[]
print(r[0]["value"][1] if r else "")'
}
# Retry a query until it returns something (Prometheus may not have scraped yet).
promq_wait() {
  local v
  for _ in $(seq "${2:-12}"); do v=$(promq "$1"); [[ -n "$v" ]] && { echo "$v"; return; }; sleep 10; done
  echo ""
}
num_eq() { python3 -c 'import sys;sys.exit(0 if sys.argv[1] and float(sys.argv[1])==float(sys.argv[2]) else 1)' "$1" "$2"; }
num_ge() { python3 -c 'import sys;sys.exit(0 if sys.argv[1] and float(sys.argv[1])>=float(sys.argv[2]) else 1)' "$1" "$2"; }

# --- 1. GPUs ---------------------------------------------------------------
step "1. GPU detection"
if [[ -z "$GPUS" ]]; then
  GPUS=$(nvidia-smi -L 2>/dev/null | grep -c '^GPU ' || true)
  [[ "$GPUS" -ge 1 ]] 2>/dev/null || { GPUS=1; warn "nvidia-smi unavailable; assuming 1 GPU (use --gpus N)"; }
fi
info "expected GPUs: $GPUS"
alloc=""
for _ in $(seq 60); do
  alloc=$(kubectl get nodes -o jsonpath='{range .items[*]}{.status.allocatable.nvidia\.com/gpu}{"\n"}{end}' | awk '{s+=$1} END{print s+0}')
  [[ "$alloc" -ge 1 ]] && break; sleep 10
done
check "node allocatable nvidia.com/gpu = $alloc (want $GPUS)" [ "$alloc" = "$GPUS" ]
if [[ "$alloc" != "$GPUS" ]]; then
  info "device plugin: $(kubectl -n gpu-operator get pods -l app=nvidia-device-plugin-daemonset --no-headers 2>/dev/null | awk '{print $1, $3}')"
  kubectl -n gpu-operator logs ds/nvidia-device-plugin-daemonset --all-containers --tail=200 2>/dev/null \
    | grep -iE 'error|fail|E[0-9]{4} ' | tail -3 | cut -c1-200 | sed 's/^/         /'
  if kubectl -n gpu-operator logs ds/nvidia-device-plugin-daemonset --all-containers --tail=200 2>/dev/null | grep -q 'too many open files'; then
    info "-> inotify limit exhausted: run ./bootstrap/host-prep.sh (raises it), then"
    info "   kubectl -n gpu-operator delete pod -l app=nvidia-device-plugin-daemonset"
  fi
  mig=$(nvidia-smi --query-gpu=mig.mode.current --format=csv,noheader 2>/dev/null | grep -c Enabled)
  [[ "${mig:-0}" -gt 0 ]] && info "-> MIG is enabled on $mig GPU(s): disable it (sudo nvidia-smi -mig 0) and reboot"
fi
label=$(kubectl -n argocd get secret in-cluster -o jsonpath='{.metadata.labels.irp\.io/gpu-count}' 2>/dev/null)
check "ArgoCD in-cluster Secret label irp.io/gpu-count = '${label}'" [ "$label" = "$GPUS" ]

# --- 2. ArgoCD -------------------------------------------------------------
step "2. ArgoCD applications (waiting up to ${WAIT_MIN} min)"
deadline=$((SECONDS + WAIT_MIN*60)); bad=""
while :; do
  apps=$(kubectl -n argocd get applications -o jsonpath='{range .items[*]}{.metadata.name} {.status.sync.status} {.status.health.status}{"\n"}{end}')
  total=$(grep -c . <<<"$apps")
  bad=$(awk '$2!="Synced" || $3!="Healthy"' <<<"$apps")
  [[ -z "$bad" && "$total" -gt 0 ]] && break
  (( SECONDS >= deadline )) && break
  printf '       %s/%s healthy, waiting... (%s)\r' "$((total - $(grep -c . <<<"$bad")))" "$total" "$(awk '{print $1}' <<<"$bad" | head -4 | paste -sd, -)"
  sleep 20
done
printf '\033[K'
if [[ -z "$bad" ]]; then
  pass "all $total Applications Synced + Healthy"
else
  fail "$(grep -c . <<<"$bad") Application(s) not Synced/Healthy:"
  while read -r name sync health; do
    info "$name: $sync / $health"
    kubectl -n argocd get application "$name" -o jsonpath='{range .status.conditions[*]}{.message}{"\n"}{end}{.status.operationState.message}{"\n"}' 2>/dev/null \
      | grep . | head -3 | cut -c1-200 | sed 's/^/         /'
  done <<<"$bad"
fi
check "ApplicationSet llama exists" kubectl -n argocd get applicationset llama -o name
param=$(kubectl -n argocd get application llama -o jsonpath='{.spec.source.helm.parameters[?(@.name=="nodeGpus")].value}' 2>/dev/null)
check "Application llama has Helm parameter nodeGpus = '${param}'" [ "$param" = "$GPUS" ]

# --- 3. Sizing -------------------------------------------------------------
step "3. vLLM sizing"
per=$(kubectl -n $NS get deploy $DEPLOY -o jsonpath='{.spec.template.spec.containers[0].resources.limits.nvidia\.com/gpu}' 2>/dev/null)
per=${per:-1}; slots=$((GPUS / per))
if (( slots > 1 )); then want_strategy=RollingUpdate; want_max=$((slots - 1)); else want_strategy=Recreate; want_max=1; fi
info "GPUs per replica: $per, slots: $slots"
strategy=$(kubectl -n $NS get deploy $DEPLOY -o jsonpath='{.spec.strategy.type}' 2>/dev/null)
check "Deployment strategy = '${strategy}' (want $want_strategy)" [ "$strategy" = "$want_strategy" ]
maxr=$(kubectl -n $NS get scaledobject $DEPLOY -o jsonpath='{.spec.maxReplicaCount}' 2>/dev/null)
check "KEDA maxReplicaCount = '${maxr}' (want $want_max)" [ "$maxr" = "$want_max" ]
ready=$(kubectl -n $NS get deploy $DEPLOY -o jsonpath='{.status.readyReplicas}' 2>/dev/null)
check "vLLM ready replicas = ${ready:-0}" [ "${ready:-0}" -ge 1 ]

# --- 4. DCGM + Prometheus --------------------------------------------------
step "4. DCGM exporter and Prometheus"
check "ConfigMap gpu-operator/dcgm-exporter-metrics exists" kubectl -n gpu-operator get configmap dcgm-exporter-metrics -o name
coll=$(kubectl -n gpu-operator get ds nvidia-dcgm-exporter -o jsonpath='{.spec.template.spec.containers[0].env[?(@.name=="DCGM_EXPORTER_COLLECTORS")].value}' 2>/dev/null)
check "dcgm-exporter uses the custom CSV ($coll)" [ "$coll" = "/etc/dcgm-exporter/dcgm-metrics.csv" ]
n=$(promq_wait 'count(DCGM_FI_DEV_GPU_UTIL)')
check "Prometheus sees ${n:-0} GPU(s) from DCGM (want $GPUS)" num_eq "${n:-0}" "$GPUS"
n=$(promq_wait 'count(DCGM_FI_DEV_GPU_UTIL{exported_namespace="llama"})' 3)
if num_ge "${n:-0}" 1; then
  pass "DCGM attributes $n GPU(s) to the llama namespace (label exported_namespace)"
else
  alt=$(promq 'count(DCGM_FI_DEV_GPU_UTIL{namespace="llama"})')
  if num_ge "${alt:-0}" 1; then
    fail "pod label is 'namespace', not 'exported_namespace': alerts/dashboards filtering on exported_namespace won't match"
  else
    fail "no DCGM series attributed to the llama namespace"
  fi
fi
for m in DCGM_FI_DEV_THERMAL_VIOLATION DCGM_FI_DEV_POWER_VIOLATION; do
  v=$(promq "count($m)")
  check "custom-CSV field $m exported" num_ge "${v:-0}" 1
done
for m in DCGM_FI_PROF_SM_ACTIVE DCGM_FI_PROF_PIPE_TENSOR_ACTIVE DCGM_FI_DEV_ECC_DBE_VOL_TOTAL DCGM_FI_PROF_NVLINK_TX_BYTES; do
  v=$(promq "count($m)")
  if num_ge "${v:-0}" 1; then pass "$m exported"; else warn "$m not exported (may be unsupported on this GPU / no NVLink)"; fi
done
v=$(promq_wait 'count(vllm:num_requests_running)' 6)
check "vLLM metrics scraped" num_ge "${v:-0}" 1
rules=$(prom_raw '/api/v1/rules' | python3 -c '
import sys,json
try: g=json.load(sys.stdin)["data"]["groups"]
except Exception: g=[]
names={x["name"] for x in g}
bad=[r["name"] for x in g for r in x["rules"] if r.get("health")!="ok"]
print("gpu.multi" in names, len(bad), ",".join(bad[:5]))')
read -r has_multi nbad badlist <<<"$rules"
check "alert group gpu.multi loaded" [ "$has_multi" = "True" ]
check "all rules evaluate without errors ${badlist:+($badlist)}" [ "${nbad:-1}" = "0" ]
firing=$(prom_raw '/api/v1/alerts' | python3 -c '
import sys,json
try: a=json.load(sys.stdin)["data"]["alerts"]
except Exception: a=[]
print(", ".join(sorted({x["labels"]["alertname"] for x in a if x["state"]=="firing" and x["labels"]["alertname"]!="Watchdog"})))')
[[ -n "$firing" ]] && info "firing alerts (informational): $firing"

# --- 5. Grafana ------------------------------------------------------------
step "5. Grafana dashboards (via $GATEWAY/grafana)"
for uid in nvidia-gpu-dcgm inference-cost vllm-inference; do
  panels=$(curl -s -m 15 -u "$GRAFANA_AUTH" "$GATEWAY/grafana/api/dashboards/uid/$uid" | python3 -c '
import sys,json
try: d=json.load(sys.stdin)["dashboard"]; print(len(d.get("panels",[])))
except Exception: print(0)')
  check "dashboard $uid loaded ($panels panels)" [ "$panels" -gt 0 ]
done

# --- 6. Inference ----------------------------------------------------------
step "6. Inference through the gateway ($GATEWAY/v1)"
KEY=$(kubectl -n $NS get secret vllm-api-key -o jsonpath='{.data.token}' 2>/dev/null | base64 -d)
AUTH=(-H "Authorization: Bearer $KEY")
MODEL=$(curl -s -m 15 "${AUTH[@]}" "$GATEWAY/v1/models" | python3 -c '
import sys,json
try: print(json.load(sys.stdin)["data"][0]["id"])
except Exception: print("")')
check "GET /v1/models -> ${MODEL:-no model}" [ -n "$MODEL" ]
if [[ -n "$MODEL" ]]; then
  out=$(curl -s -m 120 "${AUTH[@]}" -H 'content-type: application/json' "$GATEWAY/v1/chat/completions" \
    -d "{\"model\":\"$MODEL\",\"max_tokens\":20,\"messages\":[{\"role\":\"user\",\"content\":\"Say hello in five words.\"}]}" \
    | python3 -c 'import sys,json
try: print(json.load(sys.stdin)["choices"][0]["message"]["content"].strip().replace("\n"," "))
except Exception: print("")')
  check "POST /v1/chat/completions -> \"${out}\"" [ -n "$out" ]
  code=$(curl -s -o /dev/null -w '%{http_code}' -m 15 "$GATEWAY/v1/models")
  check "request without API key rejected ($code)" grep -qxE '401|403' <<<"$code"
fi

# --- 7. Rolling update under load -----------------------------------------
if (( ROLLOUT )); then
  step "7. Rolling update under load"
  if [[ "$want_strategy" != RollingUpdate ]]; then
    warn "skipped: $GPUS GPU(s) gives Recreate, which has downtime by design"
  elif [[ -z "$MODEL" ]]; then
    fail "skipped: inference isn't working"
  else
    tmp=$(mktemp -d); touch "$tmp/run"
    old=$(kubectl -n $NS get pods -l app.kubernetes.io/name=llama-8b -o jsonpath='{.items[*].metadata.name}')
    # New requests: /v1/models every 3s. In-flight: a long stream every 4s.
    # Together ~35 req/min, under the gateway's 60/min limit.
    ( while [[ -e $tmp/run ]]; do
        echo "$(date +%T) $(curl -s -o /dev/null -w '%{http_code}' -m 10 "${AUTH[@]}" "$GATEWAY/v1/models")" >>"$tmp/probe"
        sleep 3; done ) &
    gen() {
      local out
      out=$(curl -sN -m 240 -w '\nHTTP %{http_code}' "${AUTH[@]}" -H 'content-type: application/json' \
        "$GATEWAY/v1/chat/completions" -d "{\"model\":\"$MODEL\",\"stream\":true,\"max_tokens\":1000,
        \"messages\":[{\"role\":\"user\",\"content\":\"Write a very long essay about GPUs.\"}]}")
      if grep -q '^HTTP 429' <<<"$out"; then echo "$(date +%T) 429"
      elif grep -q '\[DONE\]' <<<"$out"; then echo "$(date +%T) ok"
      else echo "$(date +%T) CUT"; fi >>"$tmp/gen"
    }
    ( while [[ -e $tmp/run ]]; do gen & sleep 4; done; wait ) &
    info "load running; restarting $DEPLOY in 45s (old pod: $old)"
    sleep 45
    t0=$(date +%T)
    kubectl -n $NS rollout restart deploy/$DEPLOY >/dev/null
    info "$t0 rollout started; waiting for the new pod to load the model..."
    if kubectl -n $NS rollout status deploy/$DEPLOY --timeout="${WAIT_MIN}m" >/dev/null; then
      for p in $old; do kubectl -n $NS wait --for=delete pod/"$p" --timeout=300s >/dev/null 2>&1; done
      info "$(date +%T) old pod gone; letting load run 30s more"
      sleep 30
      rm -f "$tmp/run"; info "draining in-flight requests (up to 4 min)..."; wait
      probes=$(wc -l <"$tmp/probe"); perr=$(awk '$2!="200" && $2!="429"' "$tmp/probe" | wc -l)
      p429=$(awk '$2=="429"' "$tmp/probe" | wc -l)
      check "new requests during rollout: $perr failed of $probes (429s: $p429)" [ "$perr" -eq 0 ]
      [[ "$perr" -gt 0 ]] && awk '$2!="200" && $2!="429"' "$tmp/probe" | head -5 | sed 's/^/         /'
      gok=$(grep -c ' ok$' "$tmp/gen"); gcut=$(grep -c ' CUT$' "$tmp/gen"); g429=$(grep -c ' 429$' "$tmp/gen")
      if [[ "$gcut" -eq 0 ]]; then
        pass "in-flight streams: $gok completed, 0 cut off (429s: $g429)"
      else
        warn "in-flight streams: $gok completed, $gcut cut off (429s: $g429). Expected: vLLM v0.7.3 doesn't drain on SIGTERM"
        grep ' CUT$' "$tmp/gen" | head -5 | sed 's/^/         /'
      fi
      info "raw logs: $tmp/probe, $tmp/gen"
    else
      rm -f "$tmp/run"; wait
      fail "rollout didn't finish in ${WAIT_MIN} min"
      kubectl -n $NS get pods -o wide | sed 's/^/         /'
    fi
  fi
fi

# --- summary ---------------------------------------------------------------
printf '\n\033[1m== Summary:\033[0m \033[32m%d passed\033[0m, \033[31m%d failed\033[0m, \033[33m%d warnings\033[0m (GPUs: %s)\n' \
  "$PASS" "$FAIL" "$WARN" "$GPUS"
(( FAIL == 0 ))
