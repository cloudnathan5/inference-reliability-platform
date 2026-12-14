# 21 — One GPU or many

The same `main` branch runs on a 1-GPU or an N-GPU Brev instance. Nothing
is hand-tuned per instance:

1. `bootstrap/install.sh` counts GPUs on the host (`nvidia-smi -L`;
   override with `GPU_COUNT=N`) and labels ArgoCD's `in-cluster` cluster
   Secret `irp.io/gpu-count=<N>`.
2. `apps/llama.yaml` is an **ApplicationSet** whose cluster generator reads
   that label and passes it to the chart as `nodeGpus`.
3. The chart derives the replica ceiling and update strategy from
   `nodeGpus` and `gpu` (GPUs per replica).
4. DCGM metrics, alerts and dashboards work for any GPU count: the
   multi-GPU panels and alerts stay empty or quiet on one GPU.

Check what was detected:

```bash
kubectl -n argocd get secret in-cluster -o jsonpath='{.metadata.labels.irp\.io/gpu-count}'
kubectl get node -o jsonpath='{.items[0].status.allocatable.nvidia\.com/gpu}'
```

Change it without re-bootstrapping (ArgoCD re-renders the `llama` app):

```bash
kubectl -n argocd label secret in-cluster irp.io/gpu-count=4 --overwrite
```

## 1. How the chart sizes itself

`slots = nodeGpus / gpu` — how many replicas could fit on the node.

| nodeGpus | gpu | slots | maxReplicas (auto) | strategy (auto) |
|---|---|---|---|---|
| 1 | 1 | 1 | 1 | Recreate — today's single-GPU shape |
| 2 | 1 | 2 | 1 | RollingUpdate — the spare GPU makes updates zero-downtime |
| 4 | 1 | 4 | 3 | RollingUpdate |
| 8 | 1 | 8 | 7 | RollingUpdate |
| 4 | 4 (TP 4) | 1 | 1 | Recreate |
| 8 | 2 (TP 2) | 4 | 3 | RollingUpdate |

One slot is always held back once there are two or more: it's where the
`maxSurge: 1, maxUnavailable: 0` rollout pod lands, and it gives you
headroom if a GPU falls off the bus (`GPUCountDropped`). With one slot,
`Recreate` is the only strategy that can't deadlock.

With several replicas, the rest of the platform starts doing real work:
the EPP's queue / KV-cache / prefix-cache scorers route between replicas,
and KEDA scales on `running + waiting` per replica
(`autoscaling.targetInFlightPerReplica`, default 8).

### Chart values

| Value | Default | Effect |
|---|---|---|
| `nodeGpus` | `1` | Set by the ApplicationSet. Don't edit in `values.yaml`. |
| `gpu` | `1` | GPUs per replica. Render fails if `gpu > nodeGpus`. |
| `tensorParallelSize` | `1` | Adds `--tensor-parallel-size` to vLLM (OTLP bash path and plain `args` path). Render fails if `gpu < tensorParallelSize`. |
| `autoscaling.maxReplicas` | `auto` | Or an integer; render fails if `maxReplicas × gpu > nodeGpus`. |
| `strategy` | `{}` (auto) | Or a full Deployment strategy object. |
| `autoscaling.targetInFlightPerReplica` | `8` | KEDA threshold. No effect when min = max = 1. |

### Tensor parallel (bigger model)

Model size is a deliberate choice, not something to auto-detect. Set it in
`apps/llama.yaml` → `template.spec.source.helm.valuesObject`:

```yaml
valuesObject:
  model: meta-llama/Llama-3.3-70B-Instruct
  gpu: 4
  tensorParallelSize: 4
  shmSize: 16Gi            # NCCL uses /dev/shm between TP ranks
  resources:
    requests: {cpu: "16", memory: 64Gi}
    limits: {memory: 128Gi}
  persistence:
    hfCache: {size: 400Gi}
  probes:
    startupFailureThreshold: 360
```

Needs NVLink or PCIe P2P between the GPUs. The Kyverno shm policy only
checks that a memory `emptyDir` exists, not its size.

### Storage

`local-path` RWO is per-*node*, so replicas on one node share the HF cache
PVC. Multi-node needs a shared storage class (see
[`19-extending.md`](19-extending.md)).

### Upgrading an existing instance

`apps/llama.yaml` changed kind from Application to ApplicationSet. On a
fresh bootstrap nothing special is needed. On an instance bootstrapped
before this change, the `in-cluster` Secret doesn't exist yet, so the
ApplicationSet generates nothing. Run the `kubectl apply` of the
`in-cluster` Secret from `install.sh` (or re-run `install.sh`), then
`kubectl -n argocd delete application llama --cascade=orphan` if the old
Application lingers, so the ApplicationSet can own it.

## 2. DCGM on many GPUs

`apps/gpu-operator.yaml` now ships its own metrics CSV
(`dcgmExporter.config`, ConfigMap `dcgm-exporter-metrics`). It is a
superset of the exporter's default `dcp-metrics-included.csv`, adding:

| Field | Why |
|---|---|
| `DCGM_FI_PROF_SM_ACTIVE`, `_SM_OCCUPANCY` | Real compute activity. `DCGM_FI_DEV_GPU_UTIL` only says "a kernel was running". |
| `DCGM_FI_PROF_NVLINK_TX/RX_BYTES` | Tensor-parallel all-reduce traffic |
| `DCGM_FI_DEV_NVLINK_*_ERROR_COUNT_TOTAL` | Link health (CRC, replay, recovery) |
| `DCGM_FI_DEV_ECC_SBE/DBE_VOL_TOTAL` | **Was already used** by `GPUECCDoubleBitError` and the ECC panel but not collected by default |
| `DCGM_FI_DEV_THERMAL_VIOLATION`, `_POWER_VIOLATION` | **Was already documented** but not collected; now drives `GPUThermalThrottling` |

`DCGM_FI_PROF_*` (DCP) fields need a data-center GPU that supports
profiling; on others the exporter logs that it skips them and keeps
running. Check what you actually get:

```bash
kubectl -n gpu-operator exec ds/nvidia-dcgm-exporter -- \
  curl -s localhost:9400/metrics | grep -o '^DCGM_FI_[A-Z_]*' | sort -u
```

### Pod ↔ GPU attribution

The exporter labels each GPU with the pod holding it (via the kubelet
pod-resources API). Because the ServiceMonitor uses `honorLabels: false`,
those land in Prometheus as **`exported_pod` / `exported_namespace`** (the
unprefixed `pod`/`namespace` are the exporter's own). Everything new
filters on `exported_namespace="llama"`. Verify on a live instance:

```promql
DCGM_FI_DEV_GPU_UTIL{exported_namespace="llama"}
```

### Version pins

Operator `v24.9.0` + exporter `3.3.9-3.6.1` cover Ampere and Hopper. For
Blackwell (B200/GB200) move to GPU Operator 25.x and a 4.x exporter.
NVSwitch systems (H100/B200 SXM 8-GPU) also need Fabric Manager on the
host — that's the machine image's job, not this repo's.

## 3. Alerts that changed

| Alert | Change |
|---|---|
| `VLLMGPUUnderutilized` | `avg()` now only over GPUs bound to `llama` pods. Node-wide average fired falsely when idle GPUs diluted it. |
| `GPUThermalThrottling` | Uses `rate(DCGM_FI_DEV_THERMAL_VIOLATION)` (>10% of time throttled). The old `DCGM_FI_DEV_CLOCKS_EVENT_REASONS` series was never exported. |
| `GPUCountDropped` *(new, critical)* | Fewer GPUs reporting than 1h ago — XID 79 / fell off the bus. |
| `GPUTensorParallelImbalance` *(new)* | SM-active spread > 30% across one pod's GPUs while serving. Never fires for 1-GPU pods. |
| `GPUNVLinkErrors` *(new)* | Any NVLink CRC/recovery error in 10m. |
| `GPURowRemapFailure` *(new, critical)* | HBM row remap failed — RMA. |

## 4. Dashboards that changed

- **NVIDIA GPU (DCGM)** — `Host` and `GPU` variables filter every panel.
  New "Multi-GPU" row: GPU → pod table, SM active, tensor-core active,
  TP rank imbalance, NVLink throughput + errors, PCIe throughput,
  throttled-time %.
- **Inference cost** — `gpu_count` was a constant `1`; it's now
  `count(DCGM_FI_DEV_GPU_UTIL)`. It deliberately counts *all* GPUs (you
  pay for idle ones too), and the util-weighted "idle $/hr" panels keep
  averaging over all GPUs for the same reason.

## 5. Not covered here

- **Multi-node**: placement (`podAntiAffinity`), shared storage, and
  distributed Loki/Tempo — see [`19-extending.md`](19-extending.md).
- **MIG**: `migManager` + `mig.strategy` in the operator values to split
  one big GPU into several `nvidia.com/mig-*` resources. The chart would
  need to request the MIG resource name instead of `nvidia.com/gpu`.
- **CI**: the kind e2e job stubs out the GPU. Multi-GPU coverage is the
  helm-unittest suite `charts/llama-8b/tests/multigpu_test.yaml`
  (1, 2, 4, 8 GPUs; TP; overrides; guard rails).
